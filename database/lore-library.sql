-- EPCOT Lore Library bridge. Run as the database owner (SQL Editor).
-- Idempotent: does not change any lore content, existing account policies, or release states.
begin;
-- Allow only released content reachable through an open collection. No DM fields or puzzle keys.
create or replace function public.epcot_lore_read(p_campaign text) returns jsonb
language plpgsql stable security definer set search_path = pg_catalog as $$
declare result jsonb;
begin
  if p_campaign is null or p_campaign not in ('hero','villain') then raise exception 'Invalid campaign'; end if;
  if not exists(select 1 from public.world_supersections s left join public.world_campaign_visibility v on v.supersection_id=s.id and v.campaign=p_campaign where s.key='lore' and coalesce(v.is_visible,s.visible_to_players,false)) then
    return '{"nodes":[],"memberships":[],"links":[]}'::jsonb;
  end if;
  with released as (select * from public.world_lore_hierarchy_catalog where campaign=p_campaign and is_released),
  memberships as (select m.collection_id,m.book_id,m.sort_order from public.world_lore_collection_books m join released c on c.id=m.collection_id join released b on b.id=m.book_id),
  reachable as (select r.id,r.key,r.kind,r.title,r.subtitle,r.parent_book_id,r.installment_number,r.sort_order,r.reading_text,coalesce(r.image_url,s.map_url) as image_url,r.cover_url from released r left join public.world_sections s on s.id=r.section_id where (r.kind='collection' and exists(select 1 from memberships m where m.collection_id=r.id)) or (r.kind='book' and exists(select 1 from memberships m where m.book_id=r.id)) or (r.kind='page' and exists(select 1 from memberships m where m.book_id=r.parent_book_id))),
  links as (select x.id,x.source_node_id,x.target_node_id,x.player_label from public.world_lore_connection_catalog x join reachable a on a.id=x.source_node_id join reachable b on b.id=x.target_node_id where x.campaign=p_campaign and x.is_released)
  select jsonb_build_object('nodes',coalesce((select jsonb_agg(to_jsonb(r) order by r.sort_order,r.title) from reachable r),'[]'::jsonb),'memberships',coalesce((select jsonb_agg(to_jsonb(m) order by m.sort_order) from memberships m),'[]'::jsonb),'links',coalesce((select jsonb_agg(to_jsonb(l)) from links l),'[]'::jsonb)) into result;
  return result;
end $$;
revoke all on function public.epcot_lore_read(text) from public;
grant execute on function public.epcot_lore_read(text) to anon,authenticated;

-- DM API: existing account role checked on every call. Custom browser sessions are not a security boundary.
create or replace function public.epcot_lore_dm(p_account_id text,p_campaign text,p_action text default 'catalog',p_payload jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path = pg_catalog as $$
declare nid uuid; sid uuid; k text; flag boolean; target uuid; rel text; lid uuid; rowcount integer; outdata jsonb;
begin
  if p_account_id is null or not exists(select 1 from public.accounts a where a.id::text=p_account_id and a.active is true and a.role='dm') then raise exception 'An active DM account is required' using errcode='42501'; end if;
  if p_campaign is null or p_campaign not in ('hero','villain') then raise exception 'Invalid campaign'; end if;
  if p_action='catalog' then
    with nodes as (select to_jsonb(h) || jsonb_build_object('manual_visibility',case when h.section_id is not null then coalesce(v.is_visible,s.visible_to_players,false) else h.manual_visibility end,'image_url',coalesce(h.image_url,s.map_url),'legacy_meta',to_jsonb(m),'legacy_notes',d.secrets) as data from public.world_lore_hierarchy_catalog h left join public.world_sections s on s.id=h.section_id left join public.world_campaign_visibility v on v.section_id=h.section_id and v.campaign=h.campaign left join public.world_lore_dm_metadata m on m.section_id=h.section_id and m.campaign=h.campaign left join public.world_dm_content d on d.section_id=h.section_id and d.campaign=h.campaign where h.campaign=p_campaign)
    select jsonb_build_object('nodes',coalesce((select jsonb_agg(data) from nodes),'[]'::jsonb),'memberships',coalesce((select jsonb_agg(to_jsonb(m)) from public.world_lore_collection_books m),'[]'::jsonb),'links',coalesce((select jsonb_agg(to_jsonb(x)) from public.world_lore_connection_catalog x where x.campaign=p_campaign),'[]'::jsonb)) into outdata;
    return outdata;
  end if;
  if p_action in ('release','edit','edit_notes') then
    nid := (p_payload->>'id')::uuid;
    select section_id,kind into strict sid,k from public.world_lore_nodes where id=nid;
  end if;
  if p_action='release' then
    if jsonb_typeof(p_payload->'visible') is distinct from 'boolean' then raise exception 'Invalid visibility'; end if;
    flag := (p_payload->>'visible')::boolean;
    if sid is not null then
      insert into public.world_campaign_visibility(campaign,section_id,is_visible) values(p_campaign,sid,flag)
      on conflict(campaign,section_id) where section_id is not null do update set is_visible=excluded.is_visible,updated_at=now();
    else
      update public.world_lore_node_release set is_visible=flag,updated_at=now() where node_id=nid and campaign=p_campaign;
      if not found then raise exception 'Release record not found'; end if;
    end if;
  elsif p_action='edit' then
    if nullif(btrim(p_payload->>'title'),'') is null or length(p_payload->>'title')>250 then raise exception 'Title required (max 250 characters)'; end if;
    if length(coalesce(p_payload->>'body',''))>200000 then raise exception 'Text too long'; end if;
    if coalesce(p_payload->>'image_url','') !~ '^(https://|$)' or coalesce(p_payload->>'cover_url','') !~ '^(https://|$)' then raise exception 'Use HTTPS image URLs'; end if;
    update public.world_lore_nodes set title=btrim(p_payload->>'title'),subtitle=nullif(p_payload->>'subtitle',''),body_text=case when sid is null then nullif(p_payload->>'body','') else body_text end,image_url=nullif(p_payload->>'image_url',''),cover_url=nullif(p_payload->>'cover_url',''),puzzle_key=nullif(p_payload->>'puzzle_key',''),updated_at=now() where id=nid;
    if sid is not null then
      update public.world_sections set name=btrim(p_payload->>'title'),subtitle=nullif(p_payload->>'subtitle',''),description=coalesce(p_payload->>'body',''),map_url=nullif(p_payload->>'image_url',''),updated_at=now() where id=sid;
      update public.world_lore_nodes set body_text=null where id=nid;
    end if;
  elsif p_action='edit_notes' then
    if sid is not null then raise exception 'Legacy release notes remain authoritative; use the legacy metadata fields in SQL Editor'; end if;
    update public.world_lore_node_release set dm_notes=p_payload->>'notes',release_condition=coalesce(nullif(p_payload->>'condition',''),'Manual DM release only.'),story_beat=p_payload->>'beat',related_rose_hours=coalesce(array(select jsonb_array_elements_text(coalesce(p_payload->'hours','[]'::jsonb))::smallint),'{}'),updated_at=now() where node_id=nid and campaign=p_campaign;
    if not found then raise exception 'Release record not found'; end if;
  elsif p_action='link_release' then
    lid := (p_payload->>'id')::uuid;
    if jsonb_typeof(p_payload->'visible') is distinct from 'boolean' then raise exception 'Invalid visibility'; end if;
    flag := (p_payload->>'visible')::boolean;
    if flag and not exists(select 1 from public.world_lore_connection_catalog x join public.world_lore_hierarchy_catalog a on a.id=x.source_node_id and a.campaign=p_campaign join public.world_lore_hierarchy_catalog b on b.id=x.target_node_id and b.campaign=p_campaign where x.id=lid and x.campaign=p_campaign and a.is_released and b.is_released) then raise exception 'Release both connected records first'; end if;
    update public.world_lore_connection_release set is_visible=flag,updated_at=now() where connection_id=lid and campaign=p_campaign;
    if not found then raise exception 'Connection not found'; end if;
  elsif p_action='add_link' then
    nid := (p_payload->>'source')::uuid; target := (p_payload->>'target')::uuid; rel := p_payload->>'relation';
    if nid=target or rel is null or rel not in ('corroborates','contrasts','foreshadows','continues','shared_event','related','puzzle_piece') then raise exception 'Invalid connection'; end if;
    insert into public.world_lore_connections(source_node_id,target_node_id,relation_type,player_label,dm_notes) values(nid,target,rel,coalesce(nullif(p_payload->>'label',''),'Related reading'),coalesce(p_payload->>'notes','')) returning id into lid;
    insert into public.world_lore_connection_release(connection_id,campaign,is_visible,release_condition) select lid,c,false,'Manual DM release after both endpoints are discovered.' from unnest(array['hero','villain']) c;
  else raise exception 'Unsupported lore action'; end if;
  return jsonb_build_object('ok',true);
end $$;
revoke all on function public.epcot_lore_dm(text,text,text,jsonb) from public;
grant execute on function public.epcot_lore_dm(text,text,text,jsonb) to anon,authenticated;
notify pgrst, 'reload schema';
commit;
