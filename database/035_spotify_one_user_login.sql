-- Spotify: a plan for ONE person with a shared login, at the same NGN 650 seat price.
-- Seat price = normal_price x (1 + markup) / max_seats = 500 x 1.30 / 1 = 650. Buyers see NGN 2,500 struck through (compare price).
-- The Family invite plan and its members are not changed.
insert into service_plans (service_id, name, normal_price_kobo, compare_price_kobo, max_seats, access_type, duration_days,
  min_markup_pct, max_markup_pct, verification_required, host_proof_required, active, customer_instructions, host_instructions, notes, sort, allowed_months)
select s.id, 'Premium · 1 user', 50000, 250000, 1, 'LOGIN', 30, 30, 30, true, true, true,
  'Open Access in My Subs to see your Spotify login. It is for you alone. Please do not change the password.',
  'Type the Spotify email and password in the Login details box. Only the paying member can see it.',
  'One user, shared login, NGN 650 per month', 0, '{1,3,6,12}'
from services s where s.name = 'Spotify'
  and not exists (select 1 from service_plans p where p.service_id = s.id and p.name = 'Premium · 1 user');
