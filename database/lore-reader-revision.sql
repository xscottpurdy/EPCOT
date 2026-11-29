-- Lore reader revision: shared campaign notes and a dedicated cover action.
-- Already installed on the live EPCOT database; retained here for reinstallation.
begin;
create table if not exists public.world_lore_player_notes (
 node_id uuid not null references public.world_lore_nodes(id) on delete cascade,
 campaign text not null check(campaign in ('hero','villain')),
 content text not null default '', updated_at timestamptz not null default now(),
 primary key(node_id,campaign)
);
alter table public.world_lore_player_notes enable row level security;
revoke all on public.world_lore_player_notes from public,anon,authenticated;
create or replace function public.epcot_lore_notes(p_campaign text,p_node_id uuid,p_action text default 'read',p_content text default null,p_expected timestamptz default null,p_dm_account text default null) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
declare sid uuid; s text; stamp timestamptz; dm boolean; n integer;
begin
 if p_campaign is null or p_campaign not in ('hero','villain') then raise exception 'Invalid campaign'; end if;
 if p_action not in ('read','save') then raise exception 'Invalid action'; end if;
 dm:=p_dm_account is not null and exists(select 1 from public.accounts where id::text=p_dm_account and active is true and role='dm');
 if not (dm and p_action='read') and not exists(select 1 from jsonb_array_elements(public.epcot_lore_read(p_campaign)->'nodes') x where x->>'id'=p_node_id::text) then raise exception 'This reading is not available to this campaign' using errcode='42501'; end if;
 select section_id into strict sid from public.world_lore_nodes where id=p_node_id;
 if p_action='save' then
  if length(coalesce(p_content,''))>100000 then raise exception 'Notes are too long'; end if;
  if sid is not null then
   if p_expected is null then insert into public.world_notes(campaign,section_id,content) values(p_campaign,sid,coalesce(p_content,'')) on conflict(campaign,section_id) where section_id is not null do nothing;
   else update public.world_notes set content=coalesce(p_content,''),updated_at=clock_timestamp() where campaign=p_campaign and section_id=sid and updated_at=p_expected; end if;
  else
   if p_expected is null then insert into public.world_lore_player_notes(node_id,campaign,content) values(p_node_id,p_campaign,coalesce(p_content,'')) on conflict(node_id,campaign) do nothing;
   else update public.world_lore_player_notes set content=coalesce(p_content,''),updated_at=clock_timestamp() where node_id=p_node_id and campaign=p_campaign and updated_at=p_expected; end if;
  end if;
  get diagnostics n=row_count;
  if n<>1 then raise exception 'Another player changed these notes. Reload the shared notes before saving again.' using errcode='40001'; end if;
 end if;
 if sid is not null then select content,updated_at into s,stamp from public.world_notes where campaign=p_campaign and section_id=sid;
 else select content,updated_at into s,stamp from public.world_lore_player_notes where campaign=p_campaign and node_id=p_node_id; end if;
 return jsonb_build_object('content',coalesce(s,''),'updated_at',stamp);
end $$;
revoke all on function public.epcot_lore_notes(text,uuid,text,text,timestamptz,text) from public,anon,authenticated;
grant execute on function public.epcot_lore_notes(text,uuid,text,text,timestamptz,text) to anon,authenticated;
create or replace function public.epcot_lore_cover(p_account_id text,p_book_id uuid,p_cover_url text) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
begin
 if p_account_id is null or not exists(select 1 from public.accounts where id::text=p_account_id and active is true and role='dm') then raise exception 'An active DM account is required' using errcode='42501'; end if;
 if length(coalesce(p_cover_url,''))>4096 or coalesce(p_cover_url,'') !~ '^(https://[^[:space:]]+$|$)' then raise exception 'Use an HTTPS image URL or leave blank for the default cover'; end if;
 update public.world_lore_nodes set cover_url=nullif(p_cover_url,''),updated_at=now() where id=p_book_id and kind='book';
 if not found then raise exception 'Book not found'; end if;
 return jsonb_build_object('ok',true);
end $$;
revoke all on function public.epcot_lore_cover(text,uuid,text) from public,anon,authenticated;
grant execute on function public.epcot_lore_cover(text,uuid,text) to anon,authenticated;
notify pgrst,'reload schema';
commit;
