-- JARVIS event runtime: durable event ledger, persisted state machine, and safe domain-event capture.
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists public.jarvis_events (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  actor_id uuid references auth.users(id) on delete set null,
  event_type text not null check (char_length(event_type) between 3 and 100),
  entity_type text not null check (char_length(entity_type) between 2 and 60),
  entity_id uuid,
  summary text not null check (char_length(summary) between 1 and 240),
  payload jsonb not null default '{}'::jsonb
    check (jsonb_typeof(payload) = 'object' and octet_length(payload::text) <= 4096),
  correlation_id uuid,
  idempotency_key text,
  delivery_state text not null default 'recorded'
    check (delivery_state in ('recorded','queued','processing','processed','failed')),
  created_at timestamptz not null default now(),
  processed_at timestamptz,
  unique (workspace_id, idempotency_key)
);
create index if not exists jarvis_events_workspace_created_idx on public.jarvis_events (workspace_id, created_at desc);
create index if not exists jarvis_events_workspace_type_idx on public.jarvis_events (workspace_id, event_type, created_at desc);
create index if not exists jarvis_events_delivery_idx on public.jarvis_events (delivery_state, created_at)
  where delivery_state in ('queued','processing','failed');
alter table public.jarvis_events enable row level security;
drop policy if exists jarvis_events_select_owner on public.jarvis_events;
create policy jarvis_events_select_owner on public.jarvis_events for select to authenticated
  using (exists (select 1 from public.workspaces w where w.id=jarvis_events.workspace_id and w.owner_id=(select auth.uid())));
revoke all on public.jarvis_events from anon, authenticated;
grant select on public.jarvis_events to authenticated;

create table if not exists public.jarvis_runtime_state (
  user_id uuid not null references auth.users(id) on delete cascade,
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  state text not null default 'idle'
    check (state in ('offline','idle','listening','thinking','awaiting_approval','executing','monitoring','responding','error')),
  detail text check (detail is null or char_length(detail)<=200),
  updated_at timestamptz not null default now(),
  primary key (user_id,workspace_id)
);
alter table public.jarvis_runtime_state enable row level security;
drop policy if exists jarvis_runtime_select_own on public.jarvis_runtime_state;
create policy jarvis_runtime_select_own on public.jarvis_runtime_state for select to authenticated
  using (user_id=(select auth.uid()) and exists (select 1 from public.workspaces w where w.id=jarvis_runtime_state.workspace_id and w.owner_id=(select auth.uid())));
drop policy if exists jarvis_runtime_insert_own on public.jarvis_runtime_state;
create policy jarvis_runtime_insert_own on public.jarvis_runtime_state for insert to authenticated
  with check (user_id=(select auth.uid()) and exists (select 1 from public.workspaces w where w.id=jarvis_runtime_state.workspace_id and w.owner_id=(select auth.uid())));
drop policy if exists jarvis_runtime_update_own on public.jarvis_runtime_state;
create policy jarvis_runtime_update_own on public.jarvis_runtime_state for update to authenticated
  using (user_id=(select auth.uid()) and exists (select 1 from public.workspaces w where w.id=jarvis_runtime_state.workspace_id and w.owner_id=(select auth.uid())))
  with check (user_id=(select auth.uid()) and exists (select 1 from public.workspaces w where w.id=jarvis_runtime_state.workspace_id and w.owner_id=(select auth.uid())));
revoke all on public.jarvis_runtime_state from anon;
grant select,insert,update on public.jarvis_runtime_state to authenticated;

create or replace function public.transition_jarvis_state(p_workspace_id uuid,p_to_state text,p_detail text default null)
returns public.jarvis_runtime_state
language plpgsql security invoker set search_path=''
as $$
declare
  v_user_id uuid := auth.uid();
  v_current_state text := 'idle';
  v_allowed boolean := false;
  v_row public.jarvis_runtime_state;
begin
  if v_user_id is null then raise exception 'Authentication required' using errcode='42501'; end if;
  if p_to_state not in ('offline','idle','listening','thinking','awaiting_approval','executing','monitoring','responding','error') then
    raise exception 'Unknown JARVIS runtime state' using errcode='22023';
  end if;
  if p_detail is not null and char_length(p_detail)>200 then raise exception 'Runtime detail must be 200 characters or fewer' using errcode='22023'; end if;
  if not exists (select 1 from public.workspaces w where w.id=p_workspace_id and w.owner_id=v_user_id and w.is_active=true) then
    raise exception 'Workspace is not available to this user' using errcode='42501';
  end if;
  select s.state into v_current_state from public.jarvis_runtime_state s
   where s.user_id=v_user_id and s.workspace_id=p_workspace_id for update;
  if not found then v_current_state:='idle'; end if;
  if p_to_state=v_current_state then
    v_allowed:=true;
  else
    v_allowed:=case v_current_state
      when 'idle' then p_to_state in ('listening','thinking','monitoring','offline','error')
      when 'listening' then p_to_state in ('thinking','idle','offline','error')
      when 'thinking' then p_to_state in ('awaiting_approval','executing','responding','idle','offline','error')
      when 'awaiting_approval' then p_to_state in ('executing','responding','idle','error','offline')
      when 'executing' then p_to_state in ('thinking','monitoring','responding','idle','offline','error')
      when 'monitoring' then p_to_state in ('thinking','executing','responding','idle','offline','error')
      when 'responding' then p_to_state in ('idle','listening','thinking','offline','error')
      when 'offline' then p_to_state in ('idle','error')
      when 'error' then p_to_state in ('idle','thinking','offline')
      else false end;
  end if;
  if not v_allowed then raise exception 'Invalid JARVIS state transition: % -> %',v_current_state,p_to_state using errcode='22023'; end if;
  insert into public.jarvis_runtime_state(user_id,workspace_id,state,detail,updated_at)
    values(v_user_id,p_workspace_id,p_to_state,nullif(trim(p_detail),''),now())
  on conflict(user_id,workspace_id) do update set state=excluded.state,detail=excluded.detail,updated_at=now()
  returning * into v_row;
  return v_row;
end;
$$;
revoke all on function public.transition_jarvis_state(uuid,text,text) from public,anon;
grant execute on function public.transition_jarvis_state(uuid,text,text) to authenticated;

create or replace function private.capture_jarvis_domain_event()
returns trigger language plpgsql security definer set search_path=''
as $$
declare
  v_actor_id uuid := auth.uid();
  v_event_type text;
  v_summary text;
  v_payload jsonb := '{}'::jsonb;
begin
  if tg_table_name='tasks' then
    if tg_op='UPDATE' and old.status is not distinct from new.status and old.priority is not distinct from new.priority and old.due_at is not distinct from new.due_at then return new; end if;
    v_event_type:=case when tg_op='INSERT' then 'task.created' else 'task.changed' end;
    v_summary:=case when tg_op='INSERT' then 'Task created' else 'Task updated' end;
    v_payload:=jsonb_build_object('status',new.status,'priority',new.priority);
    if v_actor_id is null then v_actor_id:=new.created_by; end if;
  elsif tg_table_name='approvals' then
    if tg_op='UPDATE' and old.status is not distinct from new.status and old.decided_at is not distinct from new.decided_at then return new; end if;
    v_event_type:=case when tg_op='INSERT' then 'approval.requested' else 'approval.updated' end;
    v_summary:=case when tg_op='INSERT' then 'Approval requested' else 'Approval decision updated' end;
    v_payload:=jsonb_build_object('action_type',new.action_type,'risk_level',new.risk_level,'status',new.status);
    if v_actor_id is null then v_actor_id:=new.requested_by; end if;
  elsif tg_table_name='automation_runs' then
    if tg_op='UPDATE' and old.status is not distinct from new.status and old.finished_at is not distinct from new.finished_at and old.error_code is not distinct from new.error_code then return new; end if;
    v_event_type:=case when tg_op='INSERT' then 'automation.started' else 'automation.updated' end;
    v_summary:=case when tg_op='INSERT' then 'Automation run started' else 'Automation run status updated' end;
    v_payload:=jsonb_build_object('status',new.status,'error_code',new.error_code);
    if v_actor_id is null then v_actor_id:=new.initiated_by; end if;
  else return new;
  end if;
  insert into public.jarvis_events(workspace_id,actor_id,event_type,entity_type,entity_id,summary,payload)
  values(new.workspace_id,v_actor_id,v_event_type,tg_table_name,new.id,v_summary,v_payload);
  return new;
end;
$$;

create or replace function private.capture_jarvis_state_event()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
  if tg_op='UPDATE' and old.state is not distinct from new.state then return new; end if;
  insert into public.jarvis_events(workspace_id,actor_id,event_type,entity_type,entity_id,summary,payload)
  values(new.workspace_id,new.user_id,'runtime.state_changed','runtime_state',new.user_id,'JARVIS runtime state changed',jsonb_build_object('state',new.state));
  return new;
end;
$$;

drop trigger if exists jarvis_tasks_event_capture on public.tasks;
create trigger jarvis_tasks_event_capture after insert or update of status,priority,due_at on public.tasks
  for each row execute function private.capture_jarvis_domain_event();
drop trigger if exists jarvis_approvals_event_capture on public.approvals;
create trigger jarvis_approvals_event_capture after insert or update of status,decided_at on public.approvals
  for each row execute function private.capture_jarvis_domain_event();
drop trigger if exists jarvis_automation_runs_event_capture on public.automation_runs;
create trigger jarvis_automation_runs_event_capture after insert or update of status,finished_at,error_code on public.automation_runs
  for each row execute function private.capture_jarvis_domain_event();
drop trigger if exists jarvis_runtime_state_event_capture on public.jarvis_runtime_state;
create trigger jarvis_runtime_state_event_capture after insert or update of state on public.jarvis_runtime_state
  for each row execute function private.capture_jarvis_state_event();
revoke all on function private.capture_jarvis_domain_event() from public,anon,authenticated;
revoke all on function private.capture_jarvis_state_event() from public,anon,authenticated;

do $$
begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime') then
    if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='jarvis_events') then
      alter publication supabase_realtime add table public.jarvis_events;
    end if;
    if not exists(select 1 from pg_publication_tables where pubname='supabase_realtime' and schemaname='public' and tablename='jarvis_runtime_state') then
      alter publication supabase_realtime add table public.jarvis_runtime_state;
    end if;
  end if;
end $$;

-- Cover the new foreign keys flagged by the first performance advisory pass.
create index if not exists jarvis_events_actor_id_idx on public.jarvis_events(actor_id) where actor_id is not null;
create index if not exists jarvis_runtime_state_workspace_id_idx on public.jarvis_runtime_state(workspace_id);

-- Enforce legal runtime transitions even when an authenticated client writes directly.
create or replace function private.guard_jarvis_runtime_state()
returns trigger language plpgsql set search_path=''
as $$
declare v_user_id uuid := auth.uid(); v_allowed boolean := false;
begin
  if v_user_id is null or v_user_id is distinct from new.user_id then
    raise exception 'Runtime state may only be changed by its owner' using errcode='42501';
  end if;
  if tg_op='INSERT' then
    if new.state<>'idle' then raise exception 'A new runtime session must begin in idle state' using errcode='22023'; end if;
    return new;
  end if;
  if new.user_id is distinct from old.user_id or new.workspace_id is distinct from old.workspace_id then
    raise exception 'Runtime state ownership and workspace cannot be changed' using errcode='42501';
  end if;
  if new.state is not distinct from old.state then return new; end if;
  v_allowed:=case old.state
    when 'idle' then new.state in ('listening','thinking','monitoring','offline','error')
    when 'listening' then new.state in ('thinking','idle','offline','error')
    when 'thinking' then new.state in ('awaiting_approval','executing','responding','idle','offline','error')
    when 'awaiting_approval' then new.state in ('executing','responding','idle','error','offline')
    when 'executing' then new.state in ('thinking','monitoring','responding','idle','offline','error')
    when 'monitoring' then new.state in ('thinking','executing','responding','idle','offline','error')
    when 'responding' then new.state in ('idle','listening','thinking','offline','error')
    when 'offline' then new.state in ('idle','error')
    when 'error' then new.state in ('idle','thinking','offline')
    else false end;
  if not v_allowed then raise exception 'Invalid JARVIS state transition: % -> %',old.state,new.state using errcode='22023'; end if;
  return new;
end; $$;
drop trigger if exists jarvis_runtime_state_guard on public.jarvis_runtime_state;
create trigger jarvis_runtime_state_guard before insert or update of state,user_id,workspace_id
on public.jarvis_runtime_state for each row execute function private.guard_jarvis_runtime_state();
revoke all on function private.guard_jarvis_runtime_state() from public,anon,authenticated;


-- First invocation creates an idle session before applying a legal transition.
create or replace function public.transition_jarvis_state(p_workspace_id uuid,p_to_state text,p_detail text default null)
returns public.jarvis_runtime_state
language plpgsql security invoker set search_path=''
as $$
declare
  v_user_id uuid := auth.uid();
  v_current_state text := 'idle';
  v_found boolean := false;
  v_allowed boolean := false;
  v_row public.jarvis_runtime_state;
begin
  if v_user_id is null then raise exception 'Authentication required' using errcode='42501'; end if;
  if p_to_state not in ('offline','idle','listening','thinking','awaiting_approval','executing','monitoring','responding','error') then
    raise exception 'Unknown JARVIS runtime state' using errcode='22023';
  end if;
  if p_detail is not null and char_length(p_detail)>200 then raise exception 'Runtime detail must be 200 characters or fewer' using errcode='22023'; end if;
  if not exists(select 1 from public.workspaces w where w.id=p_workspace_id and w.owner_id=v_user_id and w.is_active=true) then
    raise exception 'Workspace is not available to this user' using errcode='42501';
  end if;
  select s.state into v_current_state from public.jarvis_runtime_state s
   where s.user_id=v_user_id and s.workspace_id=p_workspace_id for update;
  v_found:=found;
  if not v_found then
    insert into public.jarvis_runtime_state(user_id,workspace_id,state,detail,updated_at)
    values(v_user_id,p_workspace_id,'idle','Runtime session initialized',now()) returning * into v_row;
    v_current_state:='idle';
  end if;
  if p_to_state=v_current_state then v_allowed:=true;
  else v_allowed:=case v_current_state
    when 'idle' then p_to_state in ('listening','thinking','monitoring','offline','error')
    when 'listening' then p_to_state in ('thinking','idle','offline','error')
    when 'thinking' then p_to_state in ('awaiting_approval','executing','responding','idle','offline','error')
    when 'awaiting_approval' then p_to_state in ('executing','responding','idle','error','offline')
    when 'executing' then p_to_state in ('thinking','monitoring','responding','idle','offline','error')
    when 'monitoring' then p_to_state in ('thinking','executing','responding','idle','offline','error')
    when 'responding' then p_to_state in ('idle','listening','thinking','offline','error')
    when 'offline' then p_to_state in ('idle','error')
    when 'error' then p_to_state in ('idle','thinking','offline')
    else false end;
  end if;
  if not v_allowed then raise exception 'Invalid JARVIS state transition: % -> %',v_current_state,p_to_state using errcode='22023'; end if;
  update public.jarvis_runtime_state set state=p_to_state,detail=nullif(trim(p_detail),''),updated_at=now()
   where user_id=v_user_id and workspace_id=p_workspace_id returning * into v_row;
  return v_row;
end; $$;
