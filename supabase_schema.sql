-- HAI GOMA production starter schema
-- Jalankan di Supabase SQL Editor. Jangan pernah menaruh service_role key di frontend.
create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null,
  phone text not null unique,
  city text not null,
  role text not null default 'patient' check (role in ('patient','therapist','admin')),
  stamps integer not null default 0 check (stamps between 0 and 10),
  created_at timestamptz not null default now()
);

create table if not exists public.therapist_profiles (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  gender text not null check (gender in ('Pria','Wanita')),
  qualifications text not null default '',
  service_categories text[] not null default '{}',
  coverage_cities text[] not null default '{}',
  is_available boolean not null default false,
  approved boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.bookings (
  id uuid primary key default gen_random_uuid(),
  booking_code text generated always as ('GOMA-' || upper(substr(replace(id::text,'-',''),1,8))) stored,
  patient_id uuid not null references public.profiles(id),
  therapist_id uuid references public.profiles(id),
  city text not null,
  address text not null,
  booking_date date not null,
  booking_time time not null,
  preferred_gender text not null default 'Bebas' check (preferred_gender in ('Pria','Wanita','Bebas')),
  notes text not null default '',
  services jsonb not null default '[]'::jsonb,
  total_amount integer not null default 0 check (total_amount >= 0),
  status text not null default 'pending' check (status in ('pending','accepted','completed','cancelled')),
  created_at timestamptz not null default now(),
  accepted_at timestamptz,
  completed_at timestamptz
);
create index if not exists bookings_patient_created_idx on public.bookings(patient_id,created_at desc);
create index if not exists bookings_pending_city_idx on public.bookings(status,city,created_at) where status='pending';
create index if not exists therapist_coverage_gin_idx on public.therapist_profiles using gin(coverage_cities);

-- Create profile from Supabase Auth metadata. Public sign-up can only create patient/therapist roles.
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path=public as $$
declare v_role text;
begin
  v_role := case when new.raw_user_meta_data->>'role' = 'therapist' then 'therapist' else 'patient' end;
  insert into public.profiles(id,full_name,phone,city,role)
  values(new.id,coalesce(new.raw_user_meta_data->>'full_name','Member HAI GOMA'),new.phone,coalesce(new.raw_user_meta_data->>'city','Belum diisi'),v_role);
  if v_role='therapist' then
    insert into public.therapist_profiles(user_id,gender,qualifications,coverage_cities)
    values(new.id,'Pria','','{}');
  end if;
  return new;
end; $$;
drop trigger if exists on_auth_user_created_goma on auth.users;
create trigger on_auth_user_created_goma after insert on auth.users for each row execute procedure public.handle_new_user();

create or replace function public.is_admin()
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.profiles where id=auth.uid() and role='admin');
$$;

-- Shared matching helpers: exact city or Jabodetabek regional coverage, plus therapist skill coverage.
create or replace function public.city_is_covered(p_city text,p_coverage text[])
returns boolean language sql immutable as $$
  select lower(p_city)=any(select lower(city_name) from unnest(coalesce(p_coverage,'{}'::text[])) as c(city_name))
    or (lower('jabodetabek')=any(select lower(city_name) from unnest(coalesce(p_coverage,'{}'::text[])) as c(city_name))
      and lower(p_city)=any(array['jakarta pusat','jakarta utara','jakarta selatan','jakarta barat','jakarta timur','bogor','depok','bekasi','tangerang','tangerang selatan']));
$$;
create or replace function public.services_are_qualified(p_services jsonb,p_categories text[])
returns boolean language sql immutable as $$
  select coalesce(cardinality(p_categories),0)=0 or not exists(
    select 1 from jsonb_array_elements(coalesce(p_services,'[]'::jsonb)) as svc
    where not exists(select 1 from unnest(p_categories) as cat(category_name) where lower(svc->>'name') like '%'||lower(category_name)||'%')
  );
$$;

-- Atomic first-therapist-wins claim. Matching is checked again on the server.
create or replace function public.claim_booking(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_gender text; v_city text; v_therapist record; v_updated integer;
begin
  select p.role,tp.gender,tp.coverage_cities,tp.approved,tp.is_available
    into v_therapist
    from public.profiles p join public.therapist_profiles tp on tp.user_id=p.id
    where p.id=auth.uid();
  if not found or v_therapist.role <> 'therapist' or not v_therapist.approved or not v_therapist.is_available then
    return jsonb_build_object('success',false,'message','Akun terapis belum disetujui atau sedang tidak tersedia.');
  end if;
  update public.bookings b set therapist_id=auth.uid(),status='accepted',accepted_at=now()
    where b.id=p_booking_id and b.status='pending' and b.therapist_id is null
      and (b.preferred_gender='Bebas' or b.preferred_gender=v_therapist.gender)
      and public.city_is_covered(b.city,v_therapist.coverage_cities)
      and public.services_are_qualified(b.services,(select tp.service_categories from public.therapist_profiles tp where tp.user_id=auth.uid()));
  get diagnostics v_updated = row_count;
  if v_updated=1 then return jsonb_build_object('success',true,'message','Pesanan berhasil diambil.'); end if;
  return jsonb_build_object('success',false,'message','Pesanan sudah diambil atau tidak sesuai cakupan profil Anda.');
end; $$;
revoke all on function public.claim_booking(uuid) from public;
grant execute on function public.claim_booking(uuid) to authenticated;

-- Completion is admin-only; stamp increment occurs in the same transaction, once.
create or replace function public.admin_complete_booking(p_booking_id uuid)
returns jsonb language plpgsql security definer set search_path=public as $$
declare v_patient uuid; v_updated integer;
begin
  if not public.is_admin() then raise exception 'Akses admin diperlukan'; end if;
  update public.bookings set status='completed',completed_at=now()
   where id=p_booking_id and status='accepted' returning patient_id into v_patient;
  get diagnostics v_updated = row_count;
  if v_updated=1 then update public.profiles set stamps=least(10,stamps+1) where id=v_patient; return jsonb_build_object('success',true); end if;
  return jsonb_build_object('success',false,'message','Pesanan tidak dapat diselesaikan.');
end; $$;
grant execute on function public.admin_complete_booking(uuid) to authenticated;

alter table public.profiles enable row level security;
alter table public.therapist_profiles enable row level security;
alter table public.bookings enable row level security;

-- Security-definer helper avoids RLS recursion when a patient reads the assigned therapist profile.
create or replace function public.can_view_assigned_therapist(p_therapist_id uuid)
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.bookings b where b.therapist_id=p_therapist_id and b.patient_id=auth.uid());
$$;
create or replace function public.current_user_is_patient()
returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='patient');
$$;

-- Profiles: users see their own profile, admins see all, patients see only the therapist assigned to their booking.
drop policy if exists profiles_select_self_admin on public.profiles;
create policy profiles_select_self_admin on public.profiles for select to authenticated using(
  id=auth.uid() or public.is_admin() or (role='therapist' and public.can_view_assigned_therapist(id))
);
-- Profil inti tidak dapat diedit dari client. Perubahan nomor/role dilakukan melalui alur tepercaya/admin.

-- Therapist profile: therapist manages own non-approval fields; admin manages approval; approved profiles visible for matching clients.
drop policy if exists therapist_select on public.therapist_profiles;
create policy therapist_select on public.therapist_profiles for select to authenticated using(user_id=auth.uid() or public.is_admin() or (approved=true));
drop policy if exists therapist_insert_self on public.therapist_profiles;
create policy therapist_insert_self on public.therapist_profiles for insert to authenticated with check(user_id=auth.uid() and exists(select 1 from public.profiles p where p.id=auth.uid() and p.role='therapist') and approved=false);
create or replace function public.therapist_approval_unchanged(p_user_id uuid,p_approved boolean)
returns boolean language sql stable security definer set search_path=public as $$
  select coalesce((select approved from public.therapist_profiles where user_id=p_user_id),false)=p_approved;
$$;
drop policy if exists therapist_update_self_admin on public.therapist_profiles;
create policy therapist_update_self_admin on public.therapist_profiles for update to authenticated using(user_id=auth.uid() or public.is_admin()) with check((user_id=auth.uid() and public.therapist_approval_unchanged(user_id,approved)) or public.is_admin());

-- Booking: patient creates and sees own; therapist sees pending matching jobs and own assigned jobs; admin sees all.
drop policy if exists booking_select_scope on public.bookings;
create policy booking_select_scope on public.bookings for select to authenticated using(
  patient_id=auth.uid() or therapist_id=auth.uid() or public.is_admin() or
  (status='pending' and exists(select 1 from public.profiles p join public.therapist_profiles tp on tp.user_id=p.id where p.id=auth.uid() and p.role='therapist' and tp.approved and tp.is_available and (preferred_gender='Bebas' or preferred_gender=tp.gender) and public.city_is_covered(city,tp.coverage_cities) and public.services_are_qualified(services,tp.service_categories)))
);
drop policy if exists booking_insert_patient on public.bookings;
create policy booking_insert_patient on public.bookings for insert to authenticated with check(patient_id=auth.uid() and public.current_user_is_patient() and therapist_id is null and status='pending');
drop policy if exists booking_update_admin on public.bookings;
create policy booking_update_admin on public.bookings for update to authenticated using(public.is_admin()) with check(public.is_admin());

-- Realtime subscriptions for booking changes.
do $$ begin
  alter publication supabase_realtime add table public.bookings;
exception when duplicate_object then null; when undefined_object then null;
end $$;

-- Promote the first admin manually after registering their account:
-- update public.profiles set role='admin' where phone='+628xxxxxxxxxx';
-- Keep admin role changes restricted to the SQL editor / trusted server.

-- Secure one-time password recovery codes (6 digits, single use, 5-minute expiry).
create table if not exists public.password_reset_codes (
  id uuid primary key default gen_random_uuid(),
  phone text not null,
  full_name text not null default '',
  code text not null check (code ~ '^[0-9]{6}$'),
  expires_at timestamptz not null default (now() + interval '5 minutes'),
  used_at timestamptz,
  created_at timestamptz not null default now()
);
alter table public.password_reset_codes add column if not exists full_name text not null default '';
create index if not exists password_reset_phone_created_idx on public.password_reset_codes(phone,created_at desc);
alter table public.password_reset_codes enable row level security;
drop policy if exists password_reset_admin_read on public.password_reset_codes;
create policy password_reset_admin_read on public.password_reset_codes for select to authenticated using(public.is_admin());

-- Called from the public forgot-password screen. The code is never returned to the caller.
create or replace function public.request_password_reset_code(p_phone text)
returns jsonb language plpgsql security definer set search_path=public,auth,extensions as $$
declare v_phone text; v_code text; v_name text; v_bytes bytea; v_num bigint;
begin
  v_phone := regexp_replace(coalesce(p_phone,''),'[^0-9+]','','g');
  select full_name into v_name from public.profiles where phone=v_phone;
  if v_name is null then
    return jsonb_build_object('success',true,'message','Jika akun ditemukan, permintaan telah diteruskan kepada admin.');
  end if;
  update public.password_reset_codes set used_at=now() where phone=v_phone and used_at is null;
  v_bytes := gen_random_bytes(4);
  v_num := get_byte(v_bytes,0)::bigint*16777216 + get_byte(v_bytes,1)::bigint*65536 + get_byte(v_bytes,2)::bigint*256 + get_byte(v_bytes,3)::bigint;
  v_code := lpad((v_num % 1000000)::text,6,'0');
  insert into public.password_reset_codes(phone,full_name,code,expires_at) values(v_phone,v_name,v_code,now()+interval '5 minutes');
  return jsonb_build_object('success',true,'message','Jika akun ditemukan, permintaan telah diteruskan kepada admin.');
end; $$;
revoke all on function public.request_password_reset_code(text) from public;
grant execute on function public.request_password_reset_code(text) to anon,authenticated;

-- Redeem once, only before expiry; update Supabase Auth password on the server transaction.
create or replace function public.redeem_password_reset_code(p_phone text,p_code text,p_new_password text)
returns jsonb language plpgsql security definer set search_path=public,auth,extensions as $$
declare v_id uuid; v_reset_id uuid;
begin
  if length(coalesce(p_new_password,'')) < 8 then
    return jsonb_build_object('success',false,'message','Password minimal 8 karakter.');
  end if;
  select id into v_id from public.profiles where phone=p_phone;
  if v_id is null then return jsonb_build_object('success',false,'message','Kode atau akun tidak valid.'); end if;
  select id into v_reset_id from public.password_reset_codes
    where phone=p_phone and code=p_code and used_at is null and expires_at>now()
    order by created_at desc limit 1 for update;
  if v_reset_id is null then return jsonb_build_object('success',false,'message','Kode tidak valid, sudah dipakai, atau kedaluwarsa.'); end if;
  update auth.users set encrypted_password=crypt(p_new_password,gen_salt('bf')),updated_at=now() where id=v_id;
  update public.password_reset_codes set used_at=now() where id=v_reset_id;
  return jsonb_build_object('success',true,'message','Password berhasil diperbarui.');
end; $$;
revoke all on function public.redeem_password_reset_code(text,text,text) from public;
grant execute on function public.redeem_password_reset_code(text,text,text) to anon,authenticated;

do $$ begin
  alter publication supabase_realtime add table public.password_reset_codes;
exception when duplicate_object then null; when undefined_object then null;
end $$;
