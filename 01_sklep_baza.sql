-- SKLEP: baza danych, wersja 1
-- Wklej całość do Supabase > SQL Editor i kliknij Run. Uruchom tylko raz.
-- Jeśli coś się nie uda, nic nie zostanie zapisane (begin/commit).
begin;

-- ===== TABELE =====

-- Dostawcy. Widzi ich tylko administrator.
create table public.suppliers (
  id bigint generated always as identity primary key,
  name text not null unique,
  feed_url text,
  feed_format text check (feed_format in ('xml','csv','api')),
  markup_percent numeric(5,2) not null default 0 check (markup_percent >= 0),
  ai_photo_consent boolean not null default false,  -- czy mamy pisemną zgodę na przymierzalnię AI
  active boolean not null default true,
  created_at timestamptz not null default now()
);

-- Produkty. Jeden wiersz = jeden model w jednym kolorze.
create table public.products (
  id bigint generated always as identity primary key,
  supplier_id bigint not null references public.suppliers(id),
  supplier_code text not null,
  name text not null,
  brand text not null,
  department text not null check (department in ('ona','on','unisex')),
  category text not null,
  color text not null,
  composition text,
  description text,
  image_urls text[] not null default '{}',
  tryon_image_url text,                             -- zdjęcie wybrane do przymierzalni
  price numeric(10,2) not null check (price > 0),
  old_price numeric(10,2) check (old_price > price),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (supplier_id, supplier_code, color)
);
create index on public.products (department, category) where active;
create index on public.products (brand) where active;

-- Rozmiary i stany magazynowe.
create table public.product_variants (
  id bigint generated always as identity primary key,
  product_id bigint not null references public.products(id) on delete cascade,
  size text not null,
  ean text unique check (ean ~ '^[0-9]{13}$'),
  stock integer not null default 0 check (stock >= 0),
  unique (product_id, size)
);

-- Ceny zakupu. Osobno, żeby klienci nigdy ich nie zobaczyli.
create table public.product_costs (
  product_id bigint primary key references public.products(id) on delete cascade,
  purchase_price numeric(10,2) not null check (purchase_price >= 0),
  updated_at timestamptz not null default now()
);

-- Historia cen, potrzebna do pokazania najniższej ceny z 30 dni przed obniżką.
create table public.price_history (
  id bigint generated always as identity primary key,
  product_id bigint not null references public.products(id) on delete cascade,
  price numeric(10,2) not null,
  changed_at timestamptz not null default now()
);
create index on public.price_history (product_id, changed_at desc);

-- Słownik importu, np. kolor "mocca" = "brązowy".
create table public.import_mappings (
  kind text not null check (kind in ('color','category','size')),
  source_value text not null,
  target_value text not null,
  primary key (kind, source_value)
);

-- Administratorzy sklepu.
create table public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

-- Ulubione klienta.
create table public.favorites (
  user_id uuid not null references auth.users(id) on delete cascade,
  product_id bigint not null references public.products(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);
create index on public.favorites (product_id);

-- Zamówienia.
create table public.orders (
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete set null,
  status text not null default 'nowe' check (status in ('nowe','oplacone','wyslane','dostarczone','anulowane','zwrot')),
  full_name text not null,
  phone text not null,
  street text not null,
  postal_code text not null,
  city text not null,
  items_total numeric(10,2) not null,
  shipping_cost numeric(10,2) not null,
  total numeric(10,2) generated always as (items_total + shipping_cost) stored,
  created_at timestamptz not null default now()
);
create index on public.orders (user_id, created_at desc);

-- Pozycje zamówienia. Nazwa i cena są zapisane tak, jak były w chwili zakupu.
create table public.order_items (
  id bigint generated always as identity primary key,
  order_id bigint not null references public.orders(id) on delete cascade,
  variant_id bigint references public.product_variants(id) on delete set null,
  product_name text not null,
  brand text not null,
  color text not null,
  size text not null,
  unit_price numeric(10,2) not null,
  quantity integer not null check (quantity between 1 and 20)
);
create index on public.order_items (order_id);
create index on public.order_items (variant_id);

-- ===== AUTOMATYKA =====
create schema if not exists private;
revoke all on schema private from public;

create function private.is_admin() returns boolean
language sql stable security definer set search_path = ''
as $$ select exists (select 1 from public.admins where user_id = (select auth.uid())) $$;

create function private.on_product_change() returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'INSERT' or new.price is distinct from old.price then
    insert into public.price_history (product_id, price) values (new.id, new.price);
  end if;
  return null;
end $$;

create function private.touch() returns trigger
language plpgsql set search_path = ''
as $$ begin new.updated_at := now(); return new; end $$;

create trigger products_touch before update on public.products
  for each row execute function private.touch();
create trigger products_price after insert or update on public.products
  for each row execute function private.on_product_change();

-- Składanie zamówienia. Ceny i stany sprawdza baza, nie przeglądarka klienta.
-- p_items: [{"variant_id": 1, "quantity": 2}, ...]
create function public.place_order(
  p_items jsonb, p_full_name text, p_phone text, p_street text, p_postal_code text, p_city text
) returns bigint
language plpgsql security definer set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_order bigint;
  v_total numeric(10,2) := 0;
  r record;
  v record;
begin
  if v_user is null then raise exception 'Zaloguj się, aby złożyć zamówienie'; end if;
  if jsonb_typeof(p_items) is distinct from 'array' or jsonb_array_length(p_items) not between 1 and 50 then
    raise exception 'Koszyk jest pusty albo za duży';
  end if;
  if coalesce(trim(p_full_name),'') = '' or coalesce(trim(p_phone),'') = '' or coalesce(trim(p_street),'') = ''
     or coalesce(trim(p_postal_code),'') = '' or coalesce(trim(p_city),'') = '' then
    raise exception 'Uzupełnij dane do wysyłki';
  end if;

  insert into public.orders (user_id, full_name, phone, street, postal_code, city, items_total, shipping_cost)
  values (v_user, trim(p_full_name), trim(p_phone), trim(p_street), trim(p_postal_code), trim(p_city), 0, 0)
  returning id into v_order;

  for r in
    select x.variant_id, sum(x.quantity) as quantity
    from jsonb_to_recordset(p_items) as x(variant_id bigint, quantity integer)
    group by x.variant_id order by x.variant_id
  loop
    if r.quantity is null or r.quantity not between 1 and 20 then
      raise exception 'Nieprawidłowa liczba sztuk';
    end if;
    select pv.size, pv.stock, p.name, p.brand, p.color, p.price into v
    from public.product_variants pv join public.products p on p.id = pv.product_id
    where pv.id = r.variant_id and p.active
    for update of pv;
    if not found then raise exception 'Produkt nie jest już dostępny'; end if;
    if v.stock < r.quantity then
      raise exception 'Za mało sztuk: %, rozmiar %', v.name, v.size;
    end if;
    update public.product_variants set stock = stock - r.quantity where id = r.variant_id;
    insert into public.order_items (order_id, variant_id, product_name, brand, color, size, unit_price, quantity)
    values (v_order, r.variant_id, v.name, v.brand, v.color, v.size, v.price, r.quantity);
    v_total := v_total + v.price * r.quantity;
  end loop;

  -- Przykładowa zasada z prototypu: dostawa 15 zł, od 300 zł gratis.
  update public.orders set items_total = v_total,
    shipping_cost = case when v_total >= 300 then 0 else 15 end
  where id = v_order;
  return v_order;
end $$;

-- ===== KTO CO WIDZI =====
alter table public.suppliers enable row level security;
alter table public.products enable row level security;
alter table public.product_variants enable row level security;
alter table public.product_costs enable row level security;
alter table public.price_history enable row level security;
alter table public.import_mappings enable row level security;
alter table public.admins enable row level security;
alter table public.favorites enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;

-- Zaczynamy od zera, potem dajemy tylko to, co potrzebne.
revoke all on all tables in schema public from anon, authenticated;
revoke all on function public.place_order(jsonb,text,text,text,text,text) from public, anon;
revoke all on all functions in schema private from public;

grant usage on schema public to anon, authenticated, service_role;
grant usage on schema private to anon, authenticated, service_role;
grant execute on function private.is_admin() to anon, authenticated, service_role;
grant execute on function public.place_order(jsonb,text,text,text,text,text) to authenticated;

-- Każdy: aktywne produkty i ich rozmiary.
grant select on public.products, public.product_variants to anon, authenticated;
create policy "aktywne produkty widzi kazdy" on public.products for select to anon, authenticated
  using (active or (select private.is_admin()));
create policy "rozmiary widocznych produktow" on public.product_variants for select to anon, authenticated
  using (exists (select 1 from public.products p where p.id = product_id));

-- Zalogowany klient: własne ulubione i własne zamówienia.
grant select, insert, delete on public.favorites to authenticated;
create policy "wlasne ulubione" on public.favorites for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
grant select on public.orders, public.order_items to authenticated;
create policy "wlasne zamowienia" on public.orders for select to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()));
create policy "pozycje wlasnych zamowien" on public.order_items for select to authenticated
  using (exists (select 1 from public.orders o where o.id = order_id));

-- Administrator: zarządza ofertą i statusem zamówień.
grant insert, update, delete on public.products, public.product_variants to authenticated;
grant select, insert, update, delete on public.suppliers, public.product_costs, public.import_mappings to authenticated;
grant select on public.price_history to authenticated;
grant update (status) on public.orders to authenticated;
create policy "admin dodaje produkty" on public.products for insert to authenticated with check ((select private.is_admin()));
create policy "admin zmienia produkty" on public.products for update to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admin usuwa produkty" on public.products for delete to authenticated using ((select private.is_admin()));
create policy "admin dodaje rozmiary" on public.product_variants for insert to authenticated with check ((select private.is_admin()));
create policy "admin zmienia rozmiary" on public.product_variants for update to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admin usuwa rozmiary" on public.product_variants for delete to authenticated using ((select private.is_admin()));
create policy "admin dostawcy" on public.suppliers for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admin ceny zakupu" on public.product_costs for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admin slownik" on public.import_mappings for all to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));
create policy "admin historia cen" on public.price_history for select to authenticated using ((select private.is_admin()));
create policy "admin status zamowien" on public.orders for update to authenticated using ((select private.is_admin())) with check ((select private.is_admin()));

-- Serwer (automatyczny import): pełny dostęp.
grant all on all tables in schema public to service_role;
grant usage, select on all sequences in schema public to service_role, authenticated;

-- ===== DANE PRZYKŁADOWE (wymyślone) =====
insert into public.suppliers (name, feed_format) values ('Dystrybutor A (przykład)', 'xml');
insert into public.products (supplier_id, supplier_code, name, brand, department, category, color, composition, price, old_price)
select s.id, x.code, x.name, x.brand, x.dep, x.cat, x.color, x.comp, x.price, x.old
from public.suppliers s, (values
  ('A-101','Sukienka midi wiązana','Lumea','ona','Sukienki','granatowy','wiskoza 100%',199.00,249.00),
  ('A-104','Koszulka basic','Harto','on','Góry','czarny','bawełna 100%',69.00,null),
  ('A-105','Bluza z kapturem','Harto','on','Góry','szary','bawełna 80%, poliester 20%',199.00,null)
) as x(code,name,brand,dep,cat,color,comp,price,old);
insert into public.product_variants (product_id, size, stock)
select p.id, z.size, z.stock from public.products p, (values ('S',4),('M',6),('L',3),('XL',0)) as z(size,stock);
insert into public.import_mappings values ('color','navy','granatowy'),('color','mocca','brązowy'),('size','38','M');

commit;
