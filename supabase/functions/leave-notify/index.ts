// leave-notify: sends the emails and calendar invites the database queued in lt_outbox.
//
// Run it on a schedule (for example every 5 minutes with Supabase Cron calling this URL)
// or from a database webhook on lt_outbox inserts. Nothing is sent until it is deployed
// and these secrets are set:
//   RESEND_API_KEY      Resend API key
//   LT_EMAIL_FROM       verified sender, e.g. "J Force Leave Tracker <leave@jforcellc.com>"
//   LT_CRON_SECRET      shared secret the caller sends in the x-lt-secret header
//   LT_DRY_RUN          optional, "true" logs what would be sent and sends nothing
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are provided by Supabase.
//
// Calendar invites go out as email with an .ics attachment, so Google Calendar and
// Outlook add them without any Google Workspace admin setup.

import { createClient } from 'npm:@supabase/supabase-js@2';
import { buildInvite, inviteSubject } from './ics.js';

const MAX_ATTEMPTS = 5;
const BATCH = 25;

type OutboxRow = {
  id: number;
  kind: 'email' | 'invite' | 'invite_cancel';
  payload: Record<string, unknown>;
  attempts: number;
};

function b64(text: string): string {
  const bytes = new TextEncoder().encode(text);
  let bin = '';
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin);
}

async function sendResend(body: Record<string, unknown>): Promise<void> {
  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${Deno.env.get('RESEND_API_KEY')}`,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify(body),
  });
  if (!res.ok) throw new Error(`Resend ${res.status}: ${await res.text()}`);
}

function emailFor(row: OutboxRow, from: string): Record<string, unknown> {
  const p = row.payload as Record<string, any>;
  if (row.kind === 'email') {
    return { from, to: p.to, subject: p.subject, text: p.text };
  }
  const method = row.kind === 'invite' ? 'REQUEST' : 'CANCEL';
  const organizer = (from.match(/<([^>]+)>/)?.[1] ?? from).trim();
  const inv = {
    method, uid: p.uid, sequence: Number(p.sequence ?? 0), summary: p.summary,
    start: p.start, end: p.end, part: p.part ?? '', organizer, attendees: p.to as string[],
  } as const;
  const ics = buildInvite(inv);
  return {
    from,
    to: p.to,
    subject: inviteSubject(inv),
    text: method === 'REQUEST'
      ? `${inv.summary}: ${inv.start}${inv.start === inv.end ? '' : ' to ' + inv.end}${inv.part ? ' (' + inv.part + ')' : ''}.`
      : `This out-of-office event was withdrawn.`,
    attachments: [{
      filename: 'invite.ics',
      content: b64(ics),
      content_type: `text/calendar; charset=utf-8; method=${method}`,
    }],
  };
}

Deno.serve(async (req) => {
  if (req.headers.get('x-lt-secret') !== Deno.env.get('LT_CRON_SECRET')) {
    return new Response('Forbidden', { status: 403 });
  }
  const from = Deno.env.get('LT_EMAIL_FROM');
  if (!from || !Deno.env.get('RESEND_API_KEY')) {
    return new Response('LT_EMAIL_FROM and RESEND_API_KEY must be set', { status: 500 });
  }
  const dryRun = Deno.env.get('LT_DRY_RUN') === 'true';
  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  });

  const { data: rows, error } = await db
    .from('lt_outbox')
    .select('id, kind, payload, attempts')
    .eq('status', 'queued')
    .lt('attempts', MAX_ATTEMPTS)
    .order('created_at')
    .limit(BATCH);
  if (error) return new Response(error.message, { status: 500 });

  const results: Array<{ id: number; ok: boolean; error?: string }> = [];
  for (const row of (rows ?? []) as OutboxRow[]) {
    const email = emailFor(row, from);
    if (dryRun) {
      console.log('DRY RUN', row.id, JSON.stringify({ ...email, attachments: undefined }));
      results.push({ id: row.id, ok: true });
      continue;
    }
    try {
      await sendResend(email);
      await db.from('lt_outbox').update({ status: 'sent', sent_at: new Date().toISOString(), attempts: row.attempts + 1 })
        .eq('id', row.id);
      results.push({ id: row.id, ok: true });
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      await db.from('lt_outbox').update({
        attempts: row.attempts + 1,
        last_error: msg.slice(0, 500),
        status: row.attempts + 1 >= MAX_ATTEMPTS ? 'failed' : 'queued',
      }).eq('id', row.id);
      results.push({ id: row.id, ok: false, error: msg });
    }
  }
  return Response.json({ processed: results.length, dryRun, results });
});
