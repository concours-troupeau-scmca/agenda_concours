-- =====================================================================
-- Mise a jour : validation des concours par la SCMCA
-- - le responsable SCMCA recoit un mail avec deux boutons (Valider / Refuser)
--   qui menent a une page de confirmation du site (lien secret par demande)
-- - seule la SCMCA (ou un admin du site) peut valider ou refuser un concours
-- - l'organisateur est prevenu par mail de la decision (avec le motif si refus)
-- A lancer une seule fois dans le SQL Editor (apres maj-copie-suivi.sql)
-- =====================================================================

-- ---------- Nouveau statut "refuse" et suivi de la decision ----------
alter table public.concours drop constraint if exists concours_statut_check;
alter table public.concours add constraint concours_statut_check
  check (statut in ('provisoire', 'confirme', 'annule', 'refuse'));

alter table public.concours add column if not exists jeton uuid;
alter table public.concours add column if not exists decision_le timestamptz;
alter table public.concours add column if not exists decision_raison text;
create unique index if not exists concours_jeton_idx on public.concours (jeton);

insert into public.parametres (cle, valeur)
values ('url_site', 'https://concours-troupeau-scmca.github.io/agenda_concours/')
on conflict (cle) do nothing;

-- ---------- Visibilite ----------
-- public : valides et annules ; organisateurs valides : + provisoires ;
-- refuses : seulement leur organisateur et les admins
drop policy if exists lecture on public.concours;
create policy lecture on public.concours for select
  using (
    (public.org_valide(organisateur_id)
      and (statut in ('confirme', 'annule') or (statut = 'provisoire' and public.est_valide())))
    or organisateur_id = auth.uid()
    or public.est_admin()
  );

-- Le jeton secret ne doit jamais etre lisible depuis le site
revoke select on public.concours from anon, authenticated;
grant select (id, organisateur_id, titre, date_debut, date_fin, commune, departement, region, adresse,
  niveaux, juges, juge_autre, championnats, inscription_ouverture, inscription_cloture,
  inscription_lien, contact, places, statut, remarques, created_at, updated_at,
  demande_envoyee_le, decision_le, decision_raison)
  on public.concours to anon, authenticated;

-- ---------- Protection du statut ----------
-- Un organisateur ne peut pas valider ou refuser lui-meme son concours.
create or replace function public.proteger_statut_concours()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or public.est_admin()
     or coalesce(current_setting('agenda.decision', true), '') = 'oui' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    if new.statut in ('confirme', 'refuse') then new.statut := 'provisoire'; end if;
    new.jeton := null; new.decision_le := null; new.decision_raison := null; new.demande_envoyee_le := null;
  else
    if new.statut in ('confirme', 'refuse') and new.statut is distinct from old.statut then
      raise exception 'Seule la SCMCA peut valider ou refuser un concours.';
    end if;
    new.jeton := old.jeton; new.decision_le := old.decision_le;
    new.decision_raison := old.decision_raison; new.demande_envoyee_le := old.demande_envoyee_le;
  end if;
  return new;
end $$;

drop trigger if exists proteger_statut on public.concours;
create trigger proteger_statut
  before insert or update on public.concours
  for each row execute function public.proteger_statut_concours();

-- ---------- Envoi de la demande a la SCMCA ----------
create or replace function public.envoyer_demande_scmca(p_id bigint)
returns timestamptz
language plpgsql
security definer
set search_path = ''
as $$
declare
  c record;
  o record;
  cle_api text;
  dest text;
  copie text;
  message jsonb;
  url text;
  nouveau_jeton uuid := gen_random_uuid();
  bouton text;
  email_orga text;
  epreuves text;
  juges text;
  champs text;
  dates text;
  corps text;
  recap text;
  maintenant timestamptz := now();
begin
  select * into c from public.concours where id = p_id;
  if not found then
    raise exception 'Concours introuvable.';
  end if;
  if not ((c.organisateur_id = auth.uid() and public.est_valide()) or public.est_admin()) then
    raise exception 'Action refusee : ce concours ne vous appartient pas.';
  end if;
  if c.statut = 'confirme' then
    raise exception 'Ce concours est deja valide par la SCMCA.';
  end if;
  if c.statut = 'annule' then
    raise exception 'Ce concours est annule.';
  end if;
  if c.demande_envoyee_le is not null and c.demande_envoyee_le > maintenant - interval '2 minutes' then
    raise exception 'Demande deja envoyee il y a moins de 2 minutes.';
  end if;

  select * into o from public.organisateurs where id = c.organisateur_id;
  select valeur into dest from public.parametres where cle = 'email_scmca';
  select valeur into copie from public.parametres where cle = 'email_copie';
  select coalesce(nullif(valeur, ''), 'https://concours-troupeau-scmca.github.io/agenda_concours/') into url
  from public.parametres where cle = 'url_site';
  url := coalesce(url, 'https://concours-troupeau-scmca.github.io/agenda_concours/');
  select decrypted_secret into cle_api from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;
  if dest is null or dest = '' then
    raise exception 'Adresse de la SCMCA non renseignee (Administration, Parametres).';
  end if;
  if cle_api is null then
    raise exception 'Envoi de mails non configure (cle Brevo absente).';
  end if;

  email_orga := coalesce(nullif(o.email, ''), (select u.email from auth.users u where u.id = c.organisateur_id));

  select string_agg(f.nom || ' - ' || n.nom, ', ' order by f.ordre, n.ordre) into epreuves
  from public.niveaux n join public.familles f on f.id = n.famille_id
  where n.id = any(c.niveaux);

  select string_agg(j.nom || coalesce(' (' || j.secteur || ')', ''), ', ') into juges
  from public.juges j where j.id = any(c.juges);
  if c.juge_autre is not null and c.juge_autre <> '' then
    juges := coalesce(juges || ', ', '') || c.juge_autre;
  end if;

  select string_agg(x.nom, ', ' order by x.ordre) into champs
  from public.championnats x where x.id = any(c.championnats);

  dates := to_char(c.date_debut, 'DD/MM/YYYY')
    || case when c.date_fin is not null and c.date_fin <> c.date_debut
            then ' au ' || to_char(c.date_fin, 'DD/MM/YYYY') else '' end;

  bouton := 'display:inline-block;padding:12px 22px;margin:4px 8px 4px 0;border-radius:6px;color:#ffffff;text-decoration:none;font-weight:bold;font-size:16px;';
  recap := '<table cellpadding="6" style="border-collapse:collapse">'
    || '<tr><td><strong>Dates</strong></td><td>' || dates || '</td></tr>'
    || '<tr><td><strong>Lieu</strong></td><td>' || public.html_esc(concat_ws(', ', c.adresse, c.commune, c.departement, c.region)) || '</td></tr>'
    || '<tr><td><strong>Épreuves</strong></td><td>' || public.html_esc(coalesce(epreuves, 'non précisées')) || '</td></tr>'
    || '<tr><td><strong>Juge(s)</strong></td><td>' || public.html_esc(coalesce(juges, 'non précisé')) || '</td></tr>'
    || '<tr><td><strong>Qualificatif pour</strong></td><td>' || public.html_esc(coalesce(champs, 'aucun')) || '</td></tr>'
    || '<tr><td><strong>Inscriptions</strong></td><td>'
      || coalesce('du ' || to_char(c.inscription_ouverture, 'DD/MM/YYYY') || ' ', '')
      || coalesce('au ' || to_char(c.inscription_cloture, 'DD/MM/YYYY'), '')
      || coalesce(' - ' || c.places || ' places', '') || '</td></tr>'
    || '<tr><td><strong>Remarques</strong></td><td>' || public.html_esc(coalesce(c.remarques, '')) || '</td></tr>'
    || '</table>'
    || '<h3>Organisateur</h3><p>' || public.html_esc(concat_ws(' - ', o.nom_club, o.responsable, o.telephone, email_orga)) || '</p>';

  -- mail a la SCMCA : recapitulatif + boutons de decision (lien secret, jamais envoye au club)
  corps := '<h2>Demande d''organisation de concours</h2>'
    || '<p>Le club <strong>' || public.html_esc(o.nom_club) || '</strong> demande l''inscription du concours suivant au calendrier :</p>'
    || recap
    || '<h3>Votre décision</h3>'
    || '<p>'
    || '<a href="' || url || '#decision/' || nouveau_jeton || '/valider" style="' || bouton || 'background:#2f7a3f;">Valider la demande</a>'
    || '<a href="' || url || '#decision/' || nouveau_jeton || '/refuser" style="' || bouton || 'background:#9e3b2c;">Refuser la demande</a>'
    || '</p>'
    || '<p style="color:#555">Le bouton ouvre une page du site qui vous demande une dernière confirmation. Une fois la demande validée, le concours apparaît automatiquement sur le calendrier officiel et l''organisateur est prévenu par mail.</p>'
    || '<p><a href="' || url || '#mois">Voir l''agenda des concours en ligne</a></p>'
    || '<p style="color:#555">Pour toute question, vous pouvez aussi répondre à ce mail : votre réponse arrivera directement chez l''organisateur.</p>'
    || '<p style="color:#777">Envoyé depuis l''Agenda des concours Troupeau.</p>';

  message := jsonb_build_object(
    'sender', jsonb_build_object('name', 'Agenda des concours Troupeau', 'email', 'scmca.concours.troupeau@gmail.com'),
    'to', jsonb_build_array(jsonb_build_object('email', dest)),
    'replyTo', jsonb_build_object('email', coalesce(email_orga, dest), 'name', coalesce(nullif(o.nom_club, ''), 'Organisateur')),
    'subject', 'Demande de concours - ' || coalesce(nullif(o.nom_club, ''), 'Club') || ' - ' || c.commune || ' - ' || dates,
    'htmlContent', corps
  );
  -- copie cachee de suivi (maintenance du site)
  if copie is not null and copie <> '' and lower(copie) <> lower(dest)
     and lower(copie) <> lower(coalesce(email_orga, '')) then
    message := message || jsonb_build_object('bcc', jsonb_build_array(jsonb_build_object('email', copie)));
  end if;

  perform net.http_post(
    url := 'https://api.brevo.com/v3/smtp/email',
    headers := jsonb_build_object('api-key', cle_api, 'Content-Type', 'application/json', 'accept', 'application/json'),
    body := message
  );

  -- accuse de reception a l'organisateur : meme recapitulatif, SANS les boutons de decision
  if email_orga is not null and lower(email_orga) <> lower(dest) then
    perform net.http_post(
      url := 'https://api.brevo.com/v3/smtp/email',
      headers := jsonb_build_object('api-key', cle_api, 'Content-Type', 'application/json', 'accept', 'application/json'),
      body := jsonb_build_object(
        'sender', jsonb_build_object('name', 'Agenda des concours Troupeau', 'email', 'scmca.concours.troupeau@gmail.com'),
        'to', jsonb_build_array(jsonb_build_object('email', email_orga)),
        'subject', 'Demande envoyee a la SCMCA - ' || c.commune || ' - ' || dates,
        'htmlContent', '<h2>Votre demande a bien été envoyée à la SCMCA</h2>'
          || '<p>Elle concerne le concours suivant :</p>' || recap
          || '<p>Vous recevrez un mail dès que la SCMCA aura pris sa décision. En attendant, le concours reste provisoire.</p>'
          || '<p><a href="' || url || '#mes-concours">Suivre mes concours</a></p>'
          || '<p style="color:#777">Envoyé depuis l''Agenda des concours Troupeau.</p>'
      )
    );
  end if;

  perform set_config('agenda.decision', 'oui', true);
  update public.concours
  set demande_envoyee_le = maintenant, jeton = nouveau_jeton,
      statut = case when statut = 'refuse' then 'provisoire' else statut end,
      decision_le = null, decision_raison = null
  where id = p_id;
  return maintenant;
end $$;

revoke all on function public.envoyer_demande_scmca(bigint) from public, anon;
grant execute on function public.envoyer_demande_scmca(bigint) to authenticated;


-- ---------- Lecture d'une demande par son lien secret (page de decision) ----------
create or replace function public.demande_par_jeton(p_jeton uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  c record;
  o record;
  res jsonb;
  autres jsonb;
begin
  select * into c from public.concours where jeton = p_jeton;
  if not found then
    return null;
  end if;
  select * into o from public.organisateurs where id = c.organisateur_id;

  select coalesce(jsonb_agg(jsonb_build_object(
      'date_debut', x.date_debut, 'date_fin', x.date_fin, 'commune', x.commune,
      'departement', x.departement, 'statut', x.statut, 'club', ox.nom_club) order by x.date_debut), '[]'::jsonb)
  into autres
  from public.concours x join public.organisateurs ox on ox.id = x.organisateur_id
  where x.id <> c.id and x.statut in ('provisoire', 'confirme') and ox.statut = 'valide'
    and x.date_debut <= coalesce(c.date_fin, c.date_debut) + 1
    and coalesce(x.date_fin, x.date_debut) >= c.date_debut - 1;

  res := jsonb_build_object(
    'club', o.nom_club, 'responsable', o.responsable, 'telephone', o.telephone,
    'email', coalesce(nullif(o.email, ''), (select u.email from auth.users u where u.id = c.organisateur_id)),
    'titre', c.titre, 'date_debut', c.date_debut, 'date_fin', c.date_fin,
    'commune', c.commune, 'departement', c.departement, 'adresse', c.adresse,
    'epreuves', (select string_agg(f.nom || ' - ' || n.nom, ', ' order by f.ordre, n.ordre)
                 from public.niveaux n join public.familles f on f.id = n.famille_id where n.id = any(c.niveaux)),
    'juges', (select string_agg(j.nom, ', ') from public.juges j where j.id = any(c.juges)),
    'juge_autre', c.juge_autre,
    'championnats', (select string_agg(x.nom, ', ' order by x.ordre) from public.championnats x where x.id = any(c.championnats)),
    'remarques', c.remarques, 'statut', c.statut,
    'demande_envoyee_le', c.demande_envoyee_le, 'decision_le', c.decision_le, 'decision_raison', c.decision_raison,
    'autres', autres);
  return res;
end $$;

revoke all on function public.demande_par_jeton(uuid) from public;
grant execute on function public.demande_par_jeton(uuid) to anon, authenticated;

-- ---------- Decision de la SCMCA (valider / refuser) ----------
create or replace function public.decider_demande(p_jeton uuid, p_decision text, p_raison text default null)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  c record;
  o record;
  cle_api text;
  copie text;
  url text;
  email_orga text;
  dates text;
  corps text;
  message jsonb;
  nouveau text;
begin
  if p_decision not in ('valider', 'refuser') then
    raise exception 'Decision inconnue.';
  end if;
  select * into c from public.concours where jeton = p_jeton for update;
  if not found then
    raise exception 'Lien invalide ou expire.';
  end if;
  if c.statut <> 'provisoire' or c.decision_le is not null then
    raise exception 'Cette demande a deja ete traitee.';
  end if;

  nouveau := case when p_decision = 'valider' then 'confirme' else 'refuse' end;
  perform set_config('agenda.decision', 'oui', true);
  update public.concours
  set statut = nouveau, decision_le = now(),
      decision_raison = case when p_decision = 'refuser' then nullif(trim(coalesce(p_raison, '')), '') else null end
  where id = c.id;

  -- mail a l'organisateur
  select * into o from public.organisateurs where id = c.organisateur_id;
  email_orga := coalesce(nullif(o.email, ''), (select u.email from auth.users u where u.id = c.organisateur_id));
  select valeur into copie from public.parametres where cle = 'email_copie';
  select coalesce(nullif(valeur, ''), 'https://concours-troupeau-scmca.github.io/agenda_concours/') into url
  from public.parametres where cle = 'url_site';
  url := coalesce(url, 'https://concours-troupeau-scmca.github.io/agenda_concours/');
  select decrypted_secret into cle_api from vault.decrypted_secrets where name = 'brevo_api_key' limit 1;

  dates := to_char(c.date_debut, 'DD/MM/YYYY')
    || case when c.date_fin is not null and c.date_fin <> c.date_debut
            then ' au ' || to_char(c.date_fin, 'DD/MM/YYYY') else '' end;

  if p_decision = 'valider' then
    corps := '<h2>Votre concours est validé</h2>'
      || '<p>Bonne nouvelle : la Société Canine Midi Côte d''Azur a validé votre concours de <strong>'
      || public.html_esc(c.commune) || '</strong> (' || dates || ').</p>'
      || '<p>Il apparaît maintenant sur le calendrier officiel : <a href="' || url || '">' || url || '</a></p>';
  else
    corps := '<h2>Votre demande de concours n''a pas été retenue</h2>'
      || '<p>La Société Canine Midi Côte d''Azur n''a pas validé votre concours de <strong>'
      || public.html_esc(c.commune) || '</strong> (' || dates || ').</p>'
      || '<p><strong>Motif :</strong> ' || public.html_esc(coalesce(nullif(trim(coalesce(p_raison, '')), ''), 'non précisé')) || '</p>'
      || '<p>Vous pouvez modifier le concours dans « Mes concours » sur le site, puis renvoyer la demande.</p>';
  end if;
  corps := corps || '<p style="color:#777">Envoyé depuis l''Agenda des concours Troupeau.</p>';

  if cle_api is not null and email_orga is not null then
    message := jsonb_build_object(
      'sender', jsonb_build_object('name', 'Agenda des concours Troupeau', 'email', 'scmca.concours.troupeau@gmail.com'),
      'to', jsonb_build_array(jsonb_build_object('email', email_orga)),
      'subject', case when p_decision = 'valider' then 'Concours valide par la SCMCA - ' else 'Demande de concours refusee - ' end
                 || c.commune || ' - ' || dates,
      'htmlContent', corps
    );
    if copie is not null and copie <> '' and lower(copie) <> lower(email_orga) then
      message := message || jsonb_build_object('bcc', jsonb_build_array(jsonb_build_object('email', copie)));
    end if;
    perform net.http_post(
      url := 'https://api.brevo.com/v3/smtp/email',
      headers := jsonb_build_object('api-key', cle_api, 'Content-Type', 'application/json', 'accept', 'application/json'),
      body := message
    );
  end if;

  return nouveau;
end $$;

revoke all on function public.decider_demande(uuid, text, text) from public;
grant execute on function public.decider_demande(uuid, text, text) to anon, authenticated;
