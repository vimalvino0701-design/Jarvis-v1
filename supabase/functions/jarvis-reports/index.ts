import { createClient } from "npm:@supabase/supabase-js@2";

const BUCKET_ID = "jarvis-report-vault";
const MAX_FILE_BYTES = 20 * 1024 * 1024;
const MIME_BY_EXTENSION: Record<string, string> = {
  xlsx: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
  xls: "application/vnd.ms-excel",
  csv: "text/csv",
};
const ALLOWED_MIME_TYPES = Object.values(MIME_BY_EXTENSION);
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, x-client-info, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
  "Cache-Control": "no-store",
};

function json(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function parseKeyMap(value: string | undefined): Record<string, string> {
  if (!value) return {};
  try {
    const parsed = JSON.parse(value);
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

function safeFileName(value: string): string {
  const leaf = value.split(/[\\/]/).pop() ?? "workbook";
  const normalized = leaf.replace(/[^a-zA-Z0-9._() -]/g, "_").trim().slice(0, 150);
  return normalized || "workbook";
}

async function getContext(req: Request) {
  const authorization = req.headers.get("Authorization") ?? "";
  if (!authorization.startsWith("Bearer ")) throw new Error("Sign in to JARVIS before using the Report Vault.");
  const url = Deno.env.get("SUPABASE_URL") ?? "";
  const publishable = parseKeyMap(Deno.env.get("SUPABASE_PUBLISHABLE_KEYS")).default
    ?? Deno.env.get("SUPABASE_ANON_KEY") ?? "";
  const secret = parseKeyMap(Deno.env.get("SUPABASE_SECRET_KEYS")).default
    ?? Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  if (!url || !publishable || !secret) throw new Error("The JARVIS Report Vault backend is not configured.");

  const userClient = createClient(url, publishable, {
    global: { headers: { Authorization: authorization } },
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const token = authorization.slice(7);
  const { data: authData, error: authError } = await userClient.auth.getUser(token);
  if (authError || !authData.user) throw new Error("Your JARVIS session is invalid or expired.");

  const admin = createClient(url, secret, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  return { user: authData.user, userClient, admin };
}

async function verifyWorkspace(userClient: ReturnType<typeof createClient>, userId: string, workspaceId: string) {
  if (!/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(workspaceId)) {
    throw new Error("Select a valid JARVIS workspace.");
  }
  const { data, error } = await userClient
    .from("workspaces")
    .select("id")
    .eq("id", workspaceId)
    .eq("owner_id", userId)
    .eq("is_active", true)
    .maybeSingle();
  if (error || !data) throw new Error("JARVIS could not verify ownership of the selected workspace.");
}

async function ensurePrivateBucket(admin: ReturnType<typeof createClient>) {
  const options = {
    public: false,
    fileSizeLimit: MAX_FILE_BYTES,
    allowedMimeTypes: ALLOWED_MIME_TYPES,
  };
  const { data: existing } = await admin.storage.getBucket(BUCKET_ID);
  if (!existing) {
    const { error } = await admin.storage.createBucket(BUCKET_ID, options);
    if (error && !/already exists|duplicate/i.test(error.message)) {
      throw new Error("JARVIS could not initialize private file storage.");
    }
  } else if (existing.public) {
    const { error } = await admin.storage.updateBucket(BUCKET_ID, options);
    if (error) throw new Error("JARVIS could not secure the existing Report Vault bucket.");
  }
}

async function listReports(admin: ReturnType<typeof createClient>, userId: string, workspaceId: string) {
  const { data: reports, error: reportError } = await admin
    .from("jarvis_reports")
    .select("id,title,status,created_at,updated_at")
    .eq("owner_id", userId)
    .eq("workspace_id", workspaceId)
    .eq("status", "active")
    .order("updated_at", { ascending: false })
    .limit(30);
  if (reportError) throw reportError;

  const ids = (reports ?? []).map((report: any) => report.id);
  let versions: any[] = [];
  if (ids.length) {
    const { data, error } = await admin
      .from("jarvis_report_versions")
      .select("id,report_id,version_number,file_name,mime_type,file_size_bytes,change_type,change_summary,created_at")
      .eq("owner_id", userId)
      .eq("workspace_id", workspaceId)
      .in("report_id", ids)
      .order("version_number", { ascending: false })
      .limit(120);
    if (error) throw error;
    versions = data ?? [];
  }

  return (reports ?? []).map((report: any) => ({
    ...report,
    versions: versions.filter((version: any) => version.report_id === report.id),
  }));
}

async function uploadWorkbook(req: Request, context: Awaited<ReturnType<typeof getContext>>) {
  const form = await req.formData();
  const workspaceId = String(form.get("workspace_id") ?? "");
  await verifyWorkspace(context.userClient, context.user.id, workspaceId);

  const file = form.get("file");
  if (!(file instanceof File)) throw new Error("Choose an Excel or CSV file first.");
  if (!file.size || file.size > MAX_FILE_BYTES) throw new Error("The workbook must be smaller than 20 MB.");
  const extension = (file.name.split(".").pop() ?? "").toLowerCase();
  const contentType = MIME_BY_EXTENSION[extension];
  if (!contentType) throw new Error("Only .xlsx, .xls and .csv files are supported.");

  await ensurePrivateBucket(context.admin);

  const reportId = String(form.get("report_id") ?? "").trim();
  let report: any = null;
  let isNewReport = !reportId;
  if (reportId) {
    const { data, error } = await context.admin
      .from("jarvis_reports")
      .select("id,title,status")
      .eq("id", reportId)
      .eq("owner_id", context.user.id)
      .eq("workspace_id", workspaceId)
      .eq("status", "active")
      .maybeSingle();
    if (error || !data) throw new Error("The selected master report is unavailable in this workspace.");
    report = data;
  } else {
    const suppliedTitle = String(form.get("title") ?? "").trim();
    const fallbackTitle = file.name.replace(/\.[^.]+$/, "").trim() || "Daily Master Report";
    const title = (suppliedTitle || fallbackTitle).slice(0, 120);
    const { data, error } = await context.admin
      .from("jarvis_reports")
      .insert({ workspace_id: workspaceId, owner_id: context.user.id, title })
      .select("id,title,status")
      .single();
    if (error || !data) throw new Error("JARVIS could not create the master report record.");
    report = data;
  }

  const { data: latest, error: latestError } = await context.admin
    .from("jarvis_report_versions")
    .select("version_number")
    .eq("report_id", report.id)
    .order("version_number", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (latestError) throw latestError;
  const versionNumber = Number(latest?.version_number ?? 0) + 1;
  const fileName = safeFileName(file.name);
  const objectPath = context.user.id + "/" + report.id + "/v" + versionNumber + "/" + fileName;

  const { error: storageError } = await context.admin.storage.from(BUCKET_ID).upload(objectPath, file, {
    contentType,
    upsert: false,
    cacheControl: "3600",
  });
  if (storageError) throw new Error("JARVIS could not save the workbook to private storage.");

  const changeType = isNewReport ? "master_upload" : "revision_upload";
  const changeSummary = isNewReport ? "Master workbook uploaded." : "New workbook revision uploaded.";
  const { data: version, error: versionError } = await context.admin
    .from("jarvis_report_versions")
    .insert({
      report_id: report.id,
      owner_id: context.user.id,
      workspace_id: workspaceId,
      version_number: versionNumber,
      storage_path: objectPath,
      file_name: fileName,
      mime_type: contentType,
      file_size_bytes: file.size,
      change_type: changeType,
      change_summary: changeSummary,
      created_by: context.user.id,
    })
    .select("id,version_number,file_name,file_size_bytes,created_at")
    .single();

  if (versionError || !version) {
    await context.admin.storage.from(BUCKET_ID).remove([objectPath]);
    if (isNewReport) await context.admin.from("jarvis_reports").delete().eq("id", report.id);
    throw new Error("JARVIS could not register the uploaded workbook version.");
  }

  await context.admin.from("jarvis_reports").update({ updated_at: new Date().toISOString() }).eq("id", report.id);
  await context.admin.from("jarvis_events").insert({
    workspace_id: workspaceId,
    actor_id: context.user.id,
    event_type: "report.version_uploaded",
    entity_type: "report",
    entity_id: report.id,
    summary: "Workbook version " + versionNumber + " saved.",
    payload: { version_id: version.id, version_number: versionNumber, file_size_bytes: file.size },
  }).then(({ error }) => {
    if (error) console.warn("Report event was not recorded:", error.code ?? "database_error");
  });

  return { report, version };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const context = await getContext(req);
    const contentType = req.headers.get("content-type") ?? "";
    if (contentType.includes("multipart/form-data")) {
      const result = await uploadWorkbook(req, context);
      return json({ ok: true, ...result });
    }

    let body: any;
    try { body = await req.json(); } catch { return json({ error: "Invalid request body." }, 400); }
    const action = String(body?.action ?? "");
    const workspaceId = String(body?.workspace_id ?? "");
    await verifyWorkspace(context.userClient, context.user.id, workspaceId);

    if (action === "list") {
      const reports = await listReports(context.admin, context.user.id, workspaceId);
      return json({ ok: true, reports });
    }

    if (action === "download") {
      const versionId = String(body?.version_id ?? "");
      if (!versionId) return json({ error: "Select a report version." }, 400);
      const { data: version, error } = await context.admin
        .from("jarvis_report_versions")
        .select("storage_path,file_name")
        .eq("id", versionId)
        .eq("owner_id", context.user.id)
        .eq("workspace_id", workspaceId)
        .maybeSingle();
      if (error || !version) return json({ error: "That report version is not available in this workspace." }, 404);
      const { data: signed, error: signError } = await context.admin
        .storage.from(BUCKET_ID).createSignedUrl(version.storage_path, 120, { download: version.file_name });
      if (signError || !signed?.signedUrl) throw new Error("JARVIS could not create a secure download link.");
      return json({ ok: true, url: signed.signedUrl, file_name: version.file_name });
    }

    return json({ error: "Unknown Report Vault action." }, 400);
  } catch (error) {
    const message = error instanceof Error ? error.message : "Report Vault request failed.";
    console.error("JARVIS Report Vault error:", message);
    const status = /sign in|session is invalid/i.test(message) ? 401 : 400;
    return json({ error: message }, status);
  }
});
