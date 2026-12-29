-- Correctif : le club ne recoit plus le mail de demande avec les boutons Valider / Refuser.
-- Il recoit un accuse de reception sans boutons. A lancer une fois dans le SQL Editor.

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


