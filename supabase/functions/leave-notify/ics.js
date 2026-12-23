// Builds an iCalendar (.ics) invite for an all-day out-of-office event.
// Plain JavaScript so it runs in the Supabase edge function (Deno) and in Node tests.

function icsDate(iso) {
  return iso.replaceAll('-', '');
}

function nextDay(iso) {
  const d = new Date(iso + 'T00:00:00Z');
  d.setUTCDate(d.getUTCDate() + 1);
  return d.toISOString().slice(0, 10);
}

function stamp(date = new Date()) {
  return date.toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '');
}

// Escape text per RFC 5545 and fold lines at 75 octets
function esc(text) {
  return String(text ?? '').replace(/\\/g, '\\\\').replace(/;/g, '\\;').replace(/,/g, '\\,').replace(/\r?\n/g, '\\n');
}
function fold(line) {
  const out = [];
  let rest = line;
  while (new TextEncoder().encode(rest).length > 75) {
    let cut = 75;
    while (new TextEncoder().encode(rest.slice(0, cut)).length > 75) cut--;
    out.push(rest.slice(0, cut));
    rest = ' ' + rest.slice(cut);
  }
  out.push(rest);
  return out.join('\r\n');
}

/**
 * @param {object} o
 * @param {'REQUEST'|'CANCEL'} o.method
 * @param {string} o.uid        stable id, the same for updates and the cancel
 * @param {number} o.sequence   higher number wins when a calendar sees an update
 * @param {string} o.summary    e.g. "Gail out of office"
 * @param {string} o.start      YYYY-MM-DD
 * @param {string} o.end        YYYY-MM-DD (inclusive, as stored in the tracker)
 * @param {string} [o.part]     'AM', 'PM', '4 hrs'... added to the title
 * @param {string} o.organizer  sender email
 * @param {string[]} o.attendees
 * @param {Date} [o.now]
 */
export function buildInvite(o) {
  const title = o.part ? `${o.summary} (${o.part})` : o.summary;
  const lines = [
    'BEGIN:VCALENDAR',
    'PRODID:-//J Force//Leave Tracker//EN',
    'VERSION:2.0',
    'CALSCALE:GREGORIAN',
    `METHOD:${o.method}`,
    'BEGIN:VEVENT',
    `UID:${o.uid}`,
    `SEQUENCE:${o.sequence ?? 0}`,
    `DTSTAMP:${stamp(o.now)}`,
    `DTSTART;VALUE=DATE:${icsDate(o.start)}`,
    `DTEND;VALUE=DATE:${icsDate(nextDay(o.end))}`,
    `SUMMARY:${esc(title)}`,
    'TRANSP:TRANSPARENT',
    'X-MICROSOFT-CDO-BUSYSTATUS:OOF',
    `ORGANIZER:mailto:${o.organizer}`,
    ...o.attendees.map((a) => `ATTENDEE;ROLE=OPT-PARTICIPANT;PARTSTAT=NEEDS-ACTION;RSVP=FALSE:mailto:${a}`),
    `STATUS:${o.method === 'CANCEL' ? 'CANCELLED' : 'CONFIRMED'}`,
    'END:VEVENT',
    'END:VCALENDAR',
  ];
  return lines.map(fold).join('\r\n') + '\r\n';
}

export function inviteSubject(o) {
  const range = o.start === o.end ? o.start : `${o.start} to ${o.end}`;
  return `${o.method === 'CANCEL' ? 'Cancelled: ' : ''}${o.summary}, ${range}`;
}
