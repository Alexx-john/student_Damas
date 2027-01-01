-- =====================================================================
--  قاعدة بيانات صفحة «التواصل مع الطلاب» كاملة، لمشروع Supabase جديد
--  ١) اكتب كلمة السر التي تريدها في السطر المشار إليه أدناه (بين علامتي ')
--  ٢) الصق الملف كله في SQL Editor واضغط Run
--  نسيت كلمة السر لاحقاً؟ أعد تشغيل الملف بكلمة جديدة: لا تُحذف أي بيانات.
-- =====================================================================
begin;
create extension if not exists pgcrypto with schema extensions;

do $$ begin
  if to_regclass('public.contact_students') is not null and to_regclass('public.contact_secret') is null then
    raise exception 'في هذا المشروع جداول قديمة. شغّل الملف في مشروع Supabase جديد.';
  end if;
end $$;

create table if not exists public.contact_secret (
  id int primary key default 1 check (id = 1),
  hash text not null
);
create table if not exists public.contact_fails (at timestamptz not null default now(), ip text not null default '');
create table if not exists public.contact_students (
  id uuid primary key default gen_random_uuid(),
  full_name text not null,
  phone text not null default '',
  governorate text not null default '',
  grade text not null default '',
  specialty text not null default '',
  notes text not null default '',
  joined boolean not null default false,
  joined_at timestamptz,
  last_contacted_at timestamptz,
  contact_count int not null default 0,
  created_at timestamptz not null default clock_timestamp()
);
create table if not exists public.contact_templates (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  body text not null,
  created_at timestamptz not null default clock_timestamp()
);

do $$
declare
  -- ▼▼▼ اكتب كلمة السر هنا بدل الكلمات العربية (8 خانات على الأقل، أحرف إنكليزية وأرقام) ▼▼▼
  v_password text := 'اكتب_كلمة_السر_هنا';
  -- ▲▲▲ ------------------------------------------------------------------------------ ▲▲▲
begin
  if v_password like 'اكتب%' then raise exception 'لم تكتب كلمة السر بعد: عدّل السطر v_password في أول الملف ثم اضغط Run من جديد.'; end if;
  v_password := translate(v_password, '٠١٢٣٤٥٦٧٨٩', '0123456789');
  if length(v_password) < 8 then raise exception 'كلمة السر قصيرة: اكتب 8 خانات على الأقل.'; end if;
  insert into public.contact_secret (id, hash) values (1, extensions.crypt(v_password, extensions.gen_salt('bf', 8)))
  on conflict (id) do update set hash = excluded.hash;
  delete from public.contact_fails;
  if not exists (select 1 from public.contact_templates) then
    insert into public.contact_templates (title, body) values ('رسالة عامة',
      E'السلام عليكم {المخاطب}،\n\nنرسل لكم ما يخص الطالب {الاسم}.\n{الملفات}\n\nمكتب الأولمبياد العلمي السوري بدرعا');
  end if;
end $$;

alter table public.contact_secret enable row level security;
alter table public.contact_fails enable row level security;
alter table public.contact_students enable row level security;
alter table public.contact_templates enable row level security;
revoke all on public.contact_secret, public.contact_fails, public.contact_students, public.contact_templates from public, anon, authenticated;

create or replace function public.contact_api(p_password text, p_action text, p_args jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_ip text := coalesce(nullif(current_setting('request.headers', true), '')::jsonb->>'cf-connecting-ip', '');
  v_id uuid := nullif(p_args->>'id', '')::uuid;
  s public.contact_students;
  t public.contact_templates;
  v jsonb;
begin
  -- القفل: 8 محاولات خاطئة من الجهاز نفسه (أو 100 من الجميع) خلال ربع ساعة
  delete from contact_fails where at < now() - interval '15 minutes';
  if (select count(*) filter (where ip = v_ip) >= 8 or count(*) >= 100 from contact_fails) then
    return jsonb_build_object('ok', false, 'error', 'locked');
  end if;
  if not exists (select 1 from contact_secret where hash = crypt(coalesce(p_password, ''), hash)) then
    insert into contact_fails (ip) values (v_ip);
    return jsonb_build_object('ok', false, 'error', 'bad_password');
  end if;

  if p_action = 'check' then
    return jsonb_build_object('ok', true, 'data', null);

  elsif p_action = 'load' then
    return jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'students',  (select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at), '[]'::jsonb) from contact_students a),
      'templates', (select coalesce(jsonb_agg(to_jsonb(a) order by a.created_at), '[]'::jsonb) from contact_templates a)));

  elsif p_action = 'password_change' then
    if length(coalesce(p_args->>'new', '')) < 4 then return jsonb_build_object('ok', false, 'error', 'short_password'); end if;
    update contact_secret set hash = crypt(p_args->>'new', gen_salt('bf', 8)) where id = 1;
    return jsonb_build_object('ok', true, 'data', null);

  elsif p_action = 'template_save' then
    if v_id is null then
      insert into contact_templates (title, body) values (coalesce(p_args->>'title', 'رسالة'), coalesce(p_args->>'body', '')) returning * into t;
    else
      update contact_templates set title = coalesce(p_args->>'title', title), body = coalesce(p_args->>'body', body) where id = v_id returning * into t;
      if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
    end if;
    return jsonb_build_object('ok', true, 'data', to_jsonb(t));

  elsif p_action = 'template_delete' then
    delete from contact_templates where id = v_id;
    return jsonb_build_object('ok', true, 'data', null);

  elsif p_action = 'student_save' then
    if btrim(coalesce(p_args->>'full_name', '')) = '' then return jsonb_build_object('ok', false, 'error', 'name_required'); end if;
    if v_id is null then
      insert into contact_students (full_name, phone, governorate, grade, specialty, notes, joined, joined_at)
      values (btrim(p_args->>'full_name'), coalesce(p_args->>'phone', ''), coalesce(p_args->>'governorate', ''), coalesce(p_args->>'grade', ''),
              coalesce(p_args->>'specialty', ''), coalesce(p_args->>'notes', ''), coalesce((p_args->>'joined')::boolean, false),
              case when (p_args->>'joined')::boolean then now() end)
      returning * into s;
    else
      update contact_students set
        full_name = btrim(p_args->>'full_name'), phone = coalesce(p_args->>'phone', phone),
        governorate = coalesce(p_args->>'governorate', governorate), grade = coalesce(p_args->>'grade', grade),
        specialty = coalesce(p_args->>'specialty', specialty), notes = coalesce(p_args->>'notes', notes),
        joined = coalesce((p_args->>'joined')::boolean, joined),
        joined_at = case when coalesce((p_args->>'joined')::boolean, joined) then coalesce(joined_at, now()) end
      where id = v_id returning * into s;
      if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
    end if;
    return jsonb_build_object('ok', true, 'data', to_jsonb(s));

  elsif p_action = 'students_import' then
    with ins as (
      insert into contact_students (full_name, phone, governorate, grade, specialty)
      select btrim(r->>'full_name'), coalesce(r->>'phone', ''), coalesce(r->>'governorate', ''), coalesce(r->>'grade', ''), coalesce(r->>'specialty', '')
      from jsonb_array_elements(coalesce(p_args->'rows', '[]'::jsonb)) r
      where btrim(coalesce(r->>'full_name', '')) <> ''
      returning *)
    select coalesce(jsonb_agg(to_jsonb(ins) order by ins.created_at), '[]'::jsonb) into v from ins;
    return jsonb_build_object('ok', true, 'data', v);

  elsif p_action = 'student_join' then
    update contact_students set joined = coalesce((p_args->>'joined')::boolean, false),
      joined_at = case when (p_args->>'joined')::boolean then now() end
    where id = v_id returning * into s;
    if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
    return jsonb_build_object('ok', true, 'data', to_jsonb(s));

  elsif p_action = 'student_sent' then
    update contact_students set last_contacted_at = now(), contact_count = contact_count + 1 where id = v_id returning * into s;
    if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
    return jsonb_build_object('ok', true, 'data', to_jsonb(s));

  elsif p_action = 'student_delete' then
    delete from contact_students where id = v_id;
    return jsonb_build_object('ok', true, 'data', null);
  end if;
  return jsonb_build_object('ok', false, 'error', 'unknown_action');
end $$;
revoke all on function public.contact_api(text, text, jsonb) from public;
grant execute on function public.contact_api(text, text, jsonb) to anon, authenticated;

-- ---------- أرقام الأهل والملفات ----------
create table if not exists public.contact_extra (
  student_id   text primary key,
  parent_name  text not null default '',
  parent_phone text not null default '',
  second_phone text not null default '',
  parent_at    timestamptz,
  parent_count int not null default 0,
  second_at    timestamptz,
  second_count int not null default 0
);

-- student_id = '*' يعني ملفاً مشتركاً يُرسل للجميع
create table if not exists public.contact_files (
  id         uuid primary key default gen_random_uuid(),
  student_id text not null,
  name       text not null,
  path       text not null unique,
  size       bigint not null default 0,
  ready      boolean not null default false,
  deleting   boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists contact_files_student on public.contact_files (student_id);

-- لا وصول مباشراً إلى الجدولين: الوصول عبر الدالة وكلمة السر فقط
alter table public.contact_extra enable row level security;
alter table public.contact_files enable row level security;
revoke all on public.contact_extra, public.contact_files from public, anon, authenticated;

create or replace function public.contact_ext(p_password text, p_action text, p_args jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_chk jsonb;
  v_id  uuid;
  v_ext text;
  v_sid text := nullif(p_args->>'student_id', '');
  f public.contact_files;
  x public.contact_extra;
  r jsonb;
begin
  -- فحص كلمة السر (ومعه القفل بعد المحاولات الخاطئة) بالدالة الأصلية نفسها
  v_chk := to_jsonb(public.contact_api(p_password => p_password, p_action => 'check', p_args => '{}'));
  if v_chk is null or (v_chk->>'ok') is distinct from 'true' then
    return coalesce(v_chk, jsonb_build_object('ok', false, 'error', 'bad_password'));
  end if;

  if p_action = 'load' then
    delete from public.contact_files where not ready and not deleting and created_at < now() - interval '1 day';
    return jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'extras', (select coalesce(jsonb_agg(to_jsonb(e)), '[]'::jsonb) from public.contact_extra e),
      'files',  (select coalesce(jsonb_agg(to_jsonb(c) order by c.created_at), '[]'::jsonb)
                 from public.contact_files c where c.ready)));

  elsif p_action = 'parents_save' then
    for r in select * from jsonb_array_elements(coalesce(p_args->'rows', '[]'::jsonb)) loop
      continue when coalesce(r->>'student_id', '') = '';
      insert into public.contact_extra as e (student_id, parent_name, parent_phone, second_phone)
      values (r->>'student_id', coalesce(r->>'parent_name', ''), coalesce(r->>'parent_phone', ''), coalesce(r->>'second_phone', ''))
      on conflict (student_id) do update set
        parent_name = excluded.parent_name, parent_phone = excluded.parent_phone, second_phone = excluded.second_phone;
    end loop;
    return jsonb_build_object('ok', true, 'data', (
      select coalesce(jsonb_agg(to_jsonb(e)), '[]'::jsonb) from public.contact_extra e
      where e.student_id in (select j->>'student_id' from jsonb_array_elements(coalesce(p_args->'rows', '[]'::jsonb)) j)));

  elsif p_action = 'sent' then
    if v_sid is null or coalesce(p_args->>'role', '') not in ('parent', 'second') then
      return jsonb_build_object('ok', false, 'error', 'not_found');
    end if;
    update public.contact_extra set
      parent_at    = case when p_args->>'role' = 'parent' then now() else parent_at end,
      parent_count = parent_count + (p_args->>'role' = 'parent')::int,
      second_at    = case when p_args->>'role' = 'second' then now() else second_at end,
      second_count = second_count + (p_args->>'role' = 'second')::int
    where student_id = v_sid returning * into x;
    if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
    return jsonb_build_object('ok', true, 'data', to_jsonb(x));

  elsif p_action = 'file_begin' then
    if v_sid is null or coalesce(p_args->>'name', '') = '' then
      return jsonb_build_object('ok', false, 'error', 'not_found');
    end if;
    v_id  := gen_random_uuid();
    v_ext := lower(coalesce(substring(p_args->>'name' from '\.([A-Za-z0-9]{1,8})$'), 'bin'));
    insert into public.contact_files (id, student_id, name, path, size)
    values (v_id, v_sid, left(p_args->>'name', 200), v_id::text || '.' || v_ext, coalesce((p_args->>'size')::bigint, 0))
    returning * into f;
    return jsonb_build_object('ok', true, 'data', to_jsonb(f));

  elsif p_action = 'file_done' then
    update public.contact_files c set ready = true
    where c.id = (p_args->>'id')::uuid
      and exists (select 1 from storage.objects o where o.bucket_id = 'student-files' and o.name = c.path)
    returning * into f;
    if not found then return jsonb_build_object('ok', false, 'error', 'upload_missing'); end if;
    return jsonb_build_object('ok', true, 'data', to_jsonb(f));

  -- الحذف على خطوتين: إذنٌ بالحذف، ثم إزالة السجل بعد حذف الملف من التخزين
  elsif p_action = 'file_delete_begin' then
    update public.contact_files set deleting = true where id = (p_args->>'id')::uuid returning * into f;
    if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
    return jsonb_build_object('ok', true, 'data', to_jsonb(f));

  elsif p_action = 'file_delete_end' then
    delete from public.contact_files c
    where c.id = (p_args->>'id')::uuid and c.deleting
      and not exists (select 1 from storage.objects o where o.bucket_id = 'student-files' and o.name = c.path);
    if not found then return jsonb_build_object('ok', false, 'error', 'file_still_there'); end if;
    return jsonb_build_object('ok', true, 'data', null);

  elsif p_action = 'student_clear' then
    delete from public.contact_extra where student_id = v_sid;
    return jsonb_build_object('ok', true, 'data', null);
  end if;

  return jsonb_build_object('ok', false, 'error', 'unknown_action');
end $$;

revoke all on function public.contact_ext(text, text, jsonb) from public;
grant execute on function public.contact_ext(text, text, jsonb) to anon, authenticated;

-- ---------- تخزين الملفات ----------
-- الروابط عشوائية لا يمكن تخمينها، ومن يملك الرابط يستطيع فتح الملف (كي يفتحه الأهل من واتساب).
insert into storage.buckets (id, name, public, file_size_limit)
values ('student-files', 'student-files', true, 20971520)
on conflict (id) do update set public = true, file_size_limit = 20971520;

-- لا رفع ولا حذف إلا لملف صدر له إذن من contact_ext (أي بعد كلمة السر)
create or replace function public.contact_file_ok(p_name text, p_mode text)
returns boolean
language sql stable security definer
set search_path = public, extensions, pg_temp
as $$
  select exists (select 1 from public.contact_files
    where path = p_name
      and case p_mode when 'upload' then not ready and not deleting and created_at > now() - interval '1 hour'
                      when 'delete' then deleting else false end);
$$;
revoke all on function public.contact_file_ok(text, text) from public;
grant execute on function public.contact_file_ok(text, text) to anon, authenticated;

drop policy if exists "contact files upload" on storage.objects;
create policy "contact files upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'student-files' and public.contact_file_ok(name, 'upload'));
drop policy if exists "contact files see deleting" on storage.objects;
create policy "contact files see deleting" on storage.objects for select to anon, authenticated
  using (bucket_id = 'student-files' and public.contact_file_ok(name, 'delete'));
drop policy if exists "contact files delete" on storage.objects;
create policy "contact files delete" on storage.objects for delete to anon, authenticated
  using (bucket_id = 'student-files' and public.contact_file_ok(name, 'delete'));

commit;
notify pgrst, 'reload schema';
