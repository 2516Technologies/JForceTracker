// node tests/ics.test.mjs
import assert from 'node:assert/strict';
import { buildInvite, inviteSubject } from '../supabase/functions/leave-notify/ics.js';

const base = { uid: 'lt-1@jforce', sequence: 3, summary: 'Bea out of office', start: '2027-03-01', end: '2027-03-02',
  organizer: 'leave@example.test', attendees: ['a@example.test', 'b@example.test'], now: new Date('2026-12-23T00:00:00Z') };
const req = buildInvite({ ...base, method: 'REQUEST' });
assert.match(req, /METHOD:REQUEST/);
assert.match(req, /DTSTART;VALUE=DATE:20270301/);
assert.match(req, /DTEND;VALUE=DATE:20270303/);          // end is exclusive: the day after the last day off
assert.match(req, /X-MICROSOFT-CDO-BUSYSTATUS:OOF/);
assert.equal((req.match(/ATTENDEE/g) || []).length, 2);
assert.ok(req.split('\r\n').every((l) => new TextEncoder().encode(l).length <= 75));
const cancel = buildInvite({ ...base, method: 'CANCEL' });
assert.match(cancel, /STATUS:CANCELLED/);
assert.match(buildInvite({ ...base, method: 'REQUEST', end: '2027-12-31', start: '2027-12-31' }), /DTEND;VALUE=DATE:20280101/);
assert.match(buildInvite({ ...base, method: 'REQUEST', part: 'AM', summary: 'Semi; colon, comma' }), /SUMMARY:Semi\\; colon\\, comma \(AM\)/);
assert.equal(inviteSubject({ ...base, method: 'CANCEL' }), 'Cancelled: Bea out of office, 2027-03-01 to 2027-03-02');
console.log('ics tests passed');
