create table if not exists public.jarvis_reports (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  owner_id uuid not null references auth.users(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 120),
  status text not null default 'active' check (status in ('active','archived')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (id, owner_id, workspace_id)
);

create table if not exists public.jarvis_report_versions (
  id uuid primary key default gen_random_uuid(),
  report_id uuid not null,
  owner_id uuid not null references auth.users(id) on delete cascade,
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  version_number integer not null check (version_number > 0),
  storage_path text not null unique,
  file_name text not null check (char_length(file_name) between 1 and 180),
  mime_type text not null check (mime_type in (
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    'application/vnd.ms-excel',
    'text/csv'
  )),
  file_size_bytes bigint not null check (file_size_bytes between 1 and 20971520),
  change_type text not null default 'master_upload'
    check (change_type in ('master_upload','revision_upload')),
  change_summary text not null default 'Workbook uploaded.'
    check (char_length(change_summary) between 1 and 240),
  created_by uuid not null references auth.users(id),
  created_at timestamptz not null default now(),
  constraint jarvis_report_versions_owner_fk
    foreign key (report_id, owner_id, workspace_id)
    references public.jarvis_reports(id, owner_id, workspace_id)
    on delete cascade,
  unique (report_id, version_number)
);

create index if not exists jarvis_reports_owner_workspace_updated_idx
  on public.jarvis_reports(owner_id, workspace_id, updated_at desc);
create index if not exists jarvis_report_versions_report_version_idx
  on public.jarvis_report_versions(report_id, version_number desc);

alter table public.jarvis_reports enable row level security;
alter table public.jarvis_report_versions enable row level security;

drop policy if exists jarvis_reports_select_owner on public.jarvis_reports;
create policy jarvis_reports_select_owner
  on public.jarvis_reports for select to authenticated
  using (
    owner_id = (select auth.uid())
    and exists (
      select 1 from public.workspaces w
      where w.id = jarvis_reports.workspace_id
        and w.owner_id = (select auth.uid())
    )
  );

drop policy if exists jarvis_report_versions_select_owner on public.jarvis_report_versions;
create policy jarvis_report_versions_select_owner
  on public.jarvis_report_versions for select to authenticated
  using (
    owner_id = (select auth.uid())
    and exists (
      select 1 from public.workspaces w
      where w.id = jarvis_report_versions.workspace_id
        and w.owner_id = (select auth.uid())
    )
  );

revoke all on public.jarvis_reports from anon, authenticated;
revoke all on public.jarvis_report_versions from anon, authenticated;
grant select on public.jarvis_reports to authenticated;
grant select on public.jarvis_report_versions to authenticated;

drop policy if exists jarvis_report_objects_select_owner on storage.objects;
create policy jarvis_report_objects_select_owner
  on storage.objects for select to authenticated
  using (
    bucket_id = 'jarvis-report-vault'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

drop policy if exists jarvis_report_objects_insert_owner on storage.objects;
create policy jarvis_report_objects_insert_owner
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'jarvis-report-vault'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

drop policy if exists jarvis_report_objects_update_owner on storage.objects;
create policy jarvis_report_objects_update_owner
  on storage.objects for update to authenticated
  using (
    bucket_id = 'jarvis-report-vault'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  )
  with check (
    bucket_id = 'jarvis-report-vault'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );

drop policy if exists jarvis_report_objects_delete_owner on storage.objects;
create policy jarvis_report_objects_delete_owner
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'jarvis-report-vault'
    and (storage.foldername(name))[1] = (select auth.uid())::text
  );
