-- =====================================================================
--  دمج الاستبيانات مع صفحة التواصل
--  يُشغَّل مرة واحدة في المشروع نفسه بعد 1_database.sql :  SQL Editor ← لصق ← Run
--  لا يحتاج إلى أي تعديل، ولا يحذف شيئاً، ويمكن إعادة تشغيله بأمان.
--  كلمة السر هي نفسها كلمة سر صفحة التواصل.
-- =====================================================================
begin;

do $$ begin
  if to_regprocedure('public.contact_ext(text,text,jsonb)') is null or to_regclass('public.contact_secret') is null then
    raise exception 'شغّل ملف 1_database.sql أولاً في هذا المشروع، ثم أعد تشغيل هذا الملف.';
  end if;
end $$;

-- رمز سري لكل طالب: به يُصنع رابطه الشخصي
alter table public.contact_students add column if not exists token text not null
  default translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/', '-_');
create unique index if not exists contact_students_token on public.contact_students (token);

create table if not exists public.sv_surveys (
  id          text primary key,
  title       text not null,
  description text not null default '',
  questions   jsonb not null default '[]'::jsonb,
  active      boolean not null default true,
  open_list   boolean not null default false,   -- هل يعمل الرابط العام (يختار الزائر اسم الطالب)؟
  created_at  timestamptz not null default now()
);
create table if not exists public.sv_responses (
  id          bigint generated always as identity primary key,
  survey_id   text not null references public.sv_surveys (id) on delete cascade,
  student_id  uuid not null references public.contact_students (id) on delete cascade,
  answers     jsonb not null,
  via         text not null default 'link',      -- link: رابط شخصي، open: رابط عام، import: منقول
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  reviewed_at timestamptz,                        -- متى راجعت الإدارة أرقام هذه الإجابة
  unique (survey_id, student_id)
);
alter table public.sv_surveys enable row level security;
alter table public.sv_responses enable row level security;
revoke all on public.sv_surveys, public.sv_responses from public, anon, authenticated;

-- ---------- الإدارة (بكلمة السر) ----------
create or replace function public.sv_admin(p_password text, p_action text, p_args jsonb default '{}'::jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_chk jsonb := contact_api(p_password, 'check', '{}'::jsonb);
  v sv_surveys;
  n int; m int;
begin
  if (v_chk->>'ok') is distinct from 'true' then return v_chk; end if;

  if p_action = 'load' then
    return jsonb_build_object('ok', true, 'data', jsonb_build_object(
      'surveys',   (select coalesce(jsonb_agg(to_jsonb(s) order by s.created_at desc), '[]'::jsonb) from sv_surveys s),
      'responses', (select coalesce(jsonb_agg(to_jsonb(r) order by r.created_at), '[]'::jsonb) from sv_responses r)));

  elsif p_action = 'survey_save' then
    if btrim(coalesce(p_args->>'title', '')) = '' or coalesce(p_args->>'id', '') !~ '^[A-Za-z0-9_-]{3,40}$'
       or jsonb_typeof(p_args->'questions') is distinct from 'array' then
      return jsonb_build_object('ok', false, 'error', 'bad_survey');
    end if;
    insert into sv_surveys as s (id, title, description, questions, active, open_list)
    values (p_args->>'id', btrim(p_args->>'title'), coalesce(p_args->>'description', ''), p_args->'questions',
            coalesce((p_args->>'active')::boolean, true), coalesce((p_args->>'open_list')::boolean, false))
    on conflict (id) do update set title = excluded.title, description = excluded.description, questions = excluded.questions,
      active = excluded.active, open_list = excluded.open_list
    returning * into v;
    return jsonb_build_object('ok', true, 'data', to_jsonb(v));

  elsif p_action = 'survey_delete' then
    delete from sv_surveys where id = p_args->>'id';
    return jsonb_build_object('ok', true, 'data', null);

  elsif p_action = 'response_delete' then
    delete from sv_responses where id = (p_args->>'id')::bigint;
    return jsonb_build_object('ok', true, 'data', null);

  elsif p_action = 'reviewed' then
    update sv_responses set reviewed_at = clock_timestamp()
    where id in (select e::bigint from jsonb_array_elements_text(coalesce(p_args->'ids', '[]'::jsonb)) e);
    return jsonb_build_object('ok', true, 'data', null);

  elsif p_action = 'import' then          -- النقل من المنصة القديمة: لا يكرر ولا يستبدل شيئاً موجوداً
    insert into sv_surveys (id, title, description, questions, active, open_list, created_at)
    select j->>'id', coalesce(j->>'title', 'استبيان'), coalesce(j->>'description', ''), coalesce(j->'questions', '[]'::jsonb),
           coalesce((j->>'active')::boolean, true), true, coalesce((j->>'created_at')::timestamptz, now())
    from jsonb_array_elements(coalesce(p_args->'surveys', '[]'::jsonb)) j
    on conflict (id) do nothing;
    get diagnostics n = row_count;
    insert into sv_responses (survey_id, student_id, answers, via, created_at, updated_at)
    select j->>'survey_id', (j->>'student_id')::uuid, j->'answers', 'import', (j->>'created_at')::timestamptz, (j->>'created_at')::timestamptz
    from jsonb_array_elements(coalesce(p_args->'responses', '[]'::jsonb)) j
    on conflict (survey_id, student_id) do nothing;
    get diagnostics m = row_count;
    return jsonb_build_object('ok', true, 'data', jsonb_build_object('surveys', n, 'responses', m));
  end if;
  return jsonb_build_object('ok', false, 'error', 'unknown_action');
end $$;

-- ---------- صفحة الأهل (بلا كلمة سر) ----------
create or replace function public.sv_public_get(p_survey text, p_token text default null)
returns jsonb
language plpgsql stable security definer
set search_path = public, pg_temp
as $$
declare v sv_surveys; s contact_students; d jsonb;
begin
  select * into v from sv_surveys where id = p_survey;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if not v.active then return jsonb_build_object('ok', false, 'error', 'closed', 'title', v.title); end if;
  d := jsonb_build_object('ok', true, 'survey', jsonb_build_object('id', v.id, 'title', v.title, 'description', v.description, 'questions', v.questions));
  if coalesce(p_token, '') <> '' then
    select * into s from contact_students where token = p_token;
    if not found then return jsonb_build_object('ok', false, 'error', 'bad_link'); end if;
    return d || jsonb_build_object('student', jsonb_build_object('name', s.full_name, 'spec', s.specialty),
      'answers', (select r.answers from sv_responses r where r.survey_id = v.id and r.student_id = s.id));
  end if;
  if not v.open_list then return jsonb_build_object('ok', false, 'error', 'need_link', 'title', v.title); end if;
  return d || jsonb_build_object('students', (select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'name', a.full_name, 'spec', a.specialty,
      'done', exists (select 1 from sv_responses r where r.survey_id = v.id and r.student_id = a.id)) order by a.specialty, a.created_at), '[]'::jsonb)
    from contact_students a));
end $$;

create or replace function public.sv_public_submit(p_survey text, p_token text, p_student text, p_answers jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare v sv_surveys; v_sid uuid;
begin
  select * into v from sv_surveys where id = p_survey;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  if not v.active then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
  if jsonb_typeof(p_answers) is distinct from 'object' or length(p_answers::text) > 30000 then
    return jsonb_build_object('ok', false, 'error', 'bad_answers');
  end if;
  if coalesce(p_token, '') <> '' then
    select id into v_sid from contact_students where token = p_token;
    if not found then return jsonb_build_object('ok', false, 'error', 'bad_link'); end if;
    -- صاحب الرابط الشخصي يستطيع تصحيح إجابته
    insert into sv_responses as r (survey_id, student_id, answers, via) values (v.id, v_sid, p_answers, 'link')
    on conflict (survey_id, student_id) do update set answers = excluded.answers, via = 'link', updated_at = clock_timestamp();
    return jsonb_build_object('ok', true);
  end if;
  if not v.open_list then return jsonb_build_object('ok', false, 'error', 'need_link'); end if;
  select id into v_sid from contact_students where id::text = p_student;
  if not found then return jsonb_build_object('ok', false, 'error', 'not_found'); end if;
  insert into sv_responses (survey_id, student_id, answers, via) values (v.id, v_sid, p_answers, 'open')
  on conflict (survey_id, student_id) do nothing;
  if not found then return jsonb_build_object('ok', false, 'error', 'dup'); end if;
  return jsonb_build_object('ok', true);
end $$;

create or replace function public.sv_public_list()
returns jsonb
language sql stable security definer
set search_path = public, pg_temp
as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'title', title, 'description', description, 'n', jsonb_array_length(questions)) order by created_at desc), '[]'::jsonb)
  from sv_surveys where active and open_list;
$$;

revoke all on function public.sv_admin(text, text, jsonb), public.sv_public_get(text, text), public.sv_public_submit(text, text, text, jsonb), public.sv_public_list() from public;
grant execute on function public.sv_admin(text, text, jsonb), public.sv_public_get(text, text), public.sv_public_submit(text, text, text, jsonb), public.sv_public_list() to anon, authenticated;

commit;
notify pgrst, 'reload schema';
