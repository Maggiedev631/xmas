-- 聖誕回條：兄弟姊妹「一家人」功能
-- 一家人共用一份回覆，統計時大人、小孩只算一次

alter table xmas_students add column if not exists family_id uuid;
create index if not exists xmas_students_family on xmas_students(family_id);

-- 家長查詢：多回傳兄弟姊妹；自己沒回覆但家人回過，就帶出家人的回覆
create or replace function xmas_lookup(p_name text, p_code text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  k text := xmas_key(p_name);
  c text := regexp_replace(coalesce(p_code, ''), '\D', '', 'g');
  s xmas_students;
  r xmas_replies;
  has_r boolean;
  fails int;
begin
  if k = '' or length(c) <> 3 then
    return json_build_object('ok', false, 'reason', 'format');
  end if;
  select count(*) into fails from xmas_fail_log
   where name_key = k and at > now() - interval '15 minutes';
  if fails >= 5 then
    return json_build_object('ok', false, 'reason', 'locked');
  end if;
  select * into s from xmas_students where name_key = k and code = c;
  if not found then
    insert into xmas_fail_log (name_key) values (k);
    return json_build_object('ok', false, 'reason', 'notfound', 'left', 4 - fails);
  end if;
  select r2.* into r from xmas_replies r2 join xmas_students s2 on s2.id = r2.student_id
   where s2.id = s.id or (s.family_id is not null and s2.family_id = s.family_id)
   order by (s2.id = s.id) desc, r2.updated_at desc limit 1;
  has_r := found;
  return json_build_object(
    'ok', true,
    'student', json_build_object('name', s.name, 'class_name', s.class_name,
                                 'care_class', s.care_class, 'eng_class', s.eng_class),
    'siblings', case when s.family_id is null then '[]'::json else coalesce((
        select json_agg(json_build_object('name', f.name, 'class_name', f.class_name) order by f.name)
          from xmas_students f where f.family_id = s.family_id and f.id <> s.id), '[]'::json) end,
    'reply', case when has_r then json_build_object(
        'attend', r.attend, 'adults', r.adults, 'kids', r.kids, 'reason', r.reason, 'updated_at', r.updated_at)
      else null end);
end $$;

-- 家長送出：一家人全部一起寫入同一份回覆
create or replace function xmas_submit(p_name text, p_code text, p_attend boolean, p_adults int, p_kids int, p_reason text default '')
returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  chk json;
  s xmas_students;
  acc boolean;
begin
  chk := xmas_lookup(p_name, p_code);
  if not (chk->>'ok')::boolean then return chk; end if;

  select is_open and (deadline is null or now() <= deadline) into acc from xmas_settings where id = 1;
  if not acc then return json_build_object('ok', false, 'reason', 'closed'); end if;

  if p_attend is null then return json_build_object('ok', false, 'reason', 'count'); end if;
  if p_attend then
    if p_adults is null or p_kids is null or p_adults < 0 or p_kids < 0
       or p_adults > 10 or p_kids > 10 or p_adults + p_kids < 1 then
      return json_build_object('ok', false, 'reason', 'count');
    end if;
  else
    p_adults := 0; p_kids := 0;
  end if;

  select * into s from xmas_students
   where name_key = xmas_key(p_name) and code = regexp_replace(p_code, '\D', '', 'g');

  insert into xmas_replies (student_id, attend, adults, kids, reason, source)
  select f.id, p_attend, p_adults, p_kids,
         case when p_attend then '' else left(trim(coalesce(p_reason, '')), 200) end, 'parent'
    from xmas_students f
   where f.id = s.id or (s.family_id is not null and f.family_id = s.family_id)
  on conflict (student_id) do update
    set attend = excluded.attend, adults = excluded.adults, kids = excluded.kids,
        reason = excluded.reason, source = 'parent', updated_at = now();

  return json_build_object('ok', true);
end $$;

-- 老師代填：也一起套到家人
create or replace function xmas_admin_set_reply(p_pw text, p_id uuid, p_attend boolean, p_adults int, p_kids int, p_reason text default '')
returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  fid uuid;
begin
  if not xmas_is_admin(p_pw) then raise exception 'unauthorized'; end if;
  select family_id into fid from xmas_students where id = p_id;
  if p_attend is null then
    delete from xmas_replies where student_id in
      (select id from xmas_students where id = p_id or (fid is not null and family_id = fid));
  else
    if not p_attend then p_adults := 0; p_kids := 0; end if;
    insert into xmas_replies (student_id, attend, adults, kids, reason, source)
    select f.id, p_attend, greatest(coalesce(p_adults, 0), 0), greatest(coalesce(p_kids, 0), 0),
           case when p_attend then '' else left(trim(coalesce(p_reason, '')), 200) end, 'teacher'
      from xmas_students f where f.id = p_id or (fid is not null and f.family_id = fid)
    on conflict (student_id) do update
      set attend = excluded.attend, adults = excluded.adults, kids = excluded.kids,
          reason = excluded.reason, source = 'teacher', updated_at = now();
  end if;
  return json_build_object('ok', true);
end $$;

-- 後台資料：多帶 family_id
create or replace function xmas_admin_data(p_pw text) returns json
language plpgsql stable security definer set search_path = public, extensions as $$
begin
  if not xmas_is_admin(p_pw) then raise exception 'unauthorized'; end if;
  return json_build_object(
    'settings', (select json_build_object(
        'title', title, 'school', school, 'event_date', event_date, 'event_time', event_time,
        'place', place, 'deadline', deadline, 'note', note, 'is_open', is_open)
      from xmas_settings where id = 1),
    'students', coalesce((select json_agg(json_build_object(
        'id', s.id, 'class_name', s.class_name, 'care_class', s.care_class, 'eng_class', s.eng_class,
        'name', s.name, 'code', s.code, 'phone', s.phone, 'parent_name', s.parent_name, 'family_id', s.family_id,
        'follow_status', s.follow_status, 'follow_note', s.follow_note, 'follow_at', s.follow_at,
        'attend', r.attend, 'adults', r.adults, 'kids', r.kids, 'reason', r.reason, 'source', r.source,
        'submitted_at', r.submitted_at, 'updated_at', r.updated_at)
        order by s.class_name, s.created_at)
      from xmas_students s left join xmas_replies r on r.student_id = s.id), '[]'::json));
end $$;

-- 設為一家人（選到的人原本若已有家人，會一起併成同一家）
-- 回覆合併：有人參加 → 全家參加，大人取最多的那筆，小孩取最多的那筆（至少等於有回覆參加的孩子數）；都沒參加 → 用最新的那筆
create or replace function xmas_admin_set_family(p_pw text, p_ids uuid[]) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  fid uuid := gen_random_uuid();
  n int;
  ra int; rk int; has_yes boolean;
  lr xmas_replies;
begin
  if not xmas_is_admin(p_pw) then raise exception 'unauthorized'; end if;
  update xmas_students set family_id = fid
   where id = any(p_ids)
      or family_id in (select family_id from xmas_students where id = any(p_ids) and family_id is not null);
  get diagnostics n = row_count;
  if n < 2 then
    update xmas_students set family_id = null where family_id = fid;
    return json_build_object('ok', false, 'reason', 'need2');
  end if;

  select bool_or(r.attend), max(r.adults) filter (where r.attend),
         greatest(max(r.kids) filter (where r.attend), count(*) filter (where r.attend))
    into has_yes, ra, rk
    from xmas_replies r join xmas_students s on s.id = r.student_id where s.family_id = fid;

  if has_yes then
    insert into xmas_replies (student_id, attend, adults, kids, reason, source)
    select s.id, true, ra, rk, '', 'teacher' from xmas_students s where s.family_id = fid
    on conflict (student_id) do update
      set attend = true, adults = ra, kids = rk, reason = '', updated_at = now();
  elsif has_yes is not null then
    select r.* into lr from xmas_replies r join xmas_students s on s.id = r.student_id
     where s.family_id = fid order by r.updated_at desc limit 1;
    insert into xmas_replies (student_id, attend, adults, kids, reason, source)
    select s.id, false, 0, 0, lr.reason, lr.source from xmas_students s where s.family_id = fid
    on conflict (student_id) do update
      set attend = false, adults = 0, kids = 0, reason = lr.reason, updated_at = now();
  end if;
  return json_build_object('ok', true, 'count', n);
end $$;

-- 從一家人移出（剩一個人時整家解除）
create or replace function xmas_admin_unset_family(p_pw text, p_id uuid) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare
  fid uuid;
begin
  if not xmas_is_admin(p_pw) then raise exception 'unauthorized'; end if;
  select family_id into fid from xmas_students where id = p_id;
  if fid is null then return json_build_object('ok', true); end if;
  update xmas_students set family_id = null where id = p_id;
  if (select count(*) from xmas_students where family_id = fid) < 2 then
    update xmas_students set family_id = null where family_id = fid;
  end if;
  return json_build_object('ok', true);
end $$;

revoke all on function xmas_admin_set_family(text, uuid[]) from public;
revoke all on function xmas_admin_unset_family(text, uuid) from public;
grant execute on function xmas_admin_set_family(text, uuid[]) to anon, authenticated;
grant execute on function xmas_admin_unset_family(text, uuid) to anon, authenticated;
grant execute on function xmas_lookup(text, text) to anon, authenticated;
grant execute on function xmas_submit(text, text, boolean, int, int, text) to anon, authenticated;
grant execute on function xmas_admin_set_reply(text, uuid, boolean, int, int, text) to anon, authenticated;
grant execute on function xmas_admin_data(text) to anon, authenticated;
