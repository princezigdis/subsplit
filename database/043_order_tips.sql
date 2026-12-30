-- The ready-made tip for an order, by service. Only the order's host or an admin can fetch it.
create or replace function public._service_tip(p_service text, p_type text) returns text
language sql immutable set search_path to 'public' as $f$
  select E'Hello, I trust you''re well.\n\n' || case
    when p_service = 'Claude' then E'Here are some tips to help you get more from Claude and hit the usage limit less often:\n\n1. Use Sonnet for everyday work. It handles most tasks well and uses much less of your limit. Keep the bigger models for very advanced work like research, complex data analysis or serious coding.\n\n2. Keep effort on medium. High effort does not always give a better answer, but it uses more of your limit.\n\n3. Start a new chat for a new topic. Long chats use more each time you reply.\n\n4. Ask clearly and put your questions in one message, and attach only the files you need.\n\nThis account is shared, so please do not change the password or email, and do not open or delete other people''s chats.'
    when p_service in ('Apple Music','Apple One','iCloud+') then 'How to join your ' || p_service || E' seat:\n\n1. Use your own Apple Account on your iPhone or iPad. Send us that email here if you have not.\n\n2. When the family invite arrives, open it on the same phone and tap Accept.\n\n3. If you are already in another Family Sharing group, leave it first.\n\nYour library, photos and playlists stay private.'
    when p_service in ('Google One','YouTube Premium','Google One + YouTube Premium','YouTube Premium + Gemini') then 'How to join your ' || p_service || E' seat:\n\n1. Send us your own Gmail address here if you have not.\n\n2. Open the Google family invite in that Gmail (check Spam too) and tap Accept.\n\n3. You need to be in the same country as the family manager, and Google only lets you change family groups once in 12 months.\n\nYour emails, files and history stay private.'
    when p_service = 'Spotify' and p_type = 'FAMILY' then E'How to join your Spotify seat:\n\n1. Open the invite link and sign in with your own Spotify account.\n\n2. If Spotify asks for a home address, type exactly the address we send you here.\n\nYour playlists and listening history stay yours.'
    when p_service = 'Microsoft 365' and p_type = 'FAMILY' then E'How to join your Microsoft 365 seat:\n\n1. Send us the email of your own Microsoft account here if you have not.\n\n2. Open the invite in your email and accept it.\n\n3. Sign in to Word, Excel or OneDrive with that same account.\n\nYour files stay private.'
    when p_service = 'Netflix' then E'Tips for your Netflix seat:\n\n1. Use only the profile given to you, and you can set a PIN on it.\n\n2. Do not change the password, email, plan or other profiles.\n\n3. Watch on one screen at a time, so others are not blocked.'
    when p_type = 'LOGIN' then 'Tips for your shared ' || p_service || E' account:\n\n1. Do not change the password, email, plan or payment details.\n\n2. Do not delete or edit other people''s work or history.\n\n3. Keep the login to yourself.\n\n4. If the login fails or asks for a code, message us here.'
    else 'How to join your ' || p_service || E' seat:\n\n1. Send us the email of your own account here if you have not.\n\n2. Open the invite in your email (check Spam too) and accept it.\n\n3. If the invite has not arrived, message us here.'
  end || E'\n\nThank you for choosing SplitSub.';
$f$;

create or replace function public.order_tip(p_membership uuid) returns text
language plpgsql stable security definer set search_path to 'public' as $$
declare v_tip text;
begin
  if auth.uid() is null or not (is_admin() or exists (select 1 from memberships where id = p_membership and host_id = auth.uid())) then
    raise exception using errcode = '42501', message = 'Only the host or support can send tips.';
  end if;
  select _service_tip(s.name, p.access_type) into v_tip from memberships m join service_plans p on p.id = m.plan_id
    join services s on s.id = p.service_id where m.id = p_membership;
  if v_tip is null then raise exception 'Order not found.'; end if;
  return v_tip;
end $$;

revoke all on function public._service_tip(text, text) from public, anon, authenticated;
revoke all on function public.order_tip(uuid) from public, anon;
grant execute on function public.order_tip(uuid) to authenticated;
