const router = require('express').Router();
const { query } = require('../db');
const { asyncHandler } = require('../middleware/errorHandler');
const { requireAuth } = require('../middleware/auth');

router.use(requireAuth);

// GET /bootstrap — same reasoning as the accounting API's version: on
// Netlify Functions, the expensive part per request is connection
// setup/cold start, not the number of SQL statements once connected. One
// function invocation running several queries beats several separate
// requests each paying that cost on their own.
router.get('/', asyncHandler(async (req, res) => {
  const isAdmin = req.user.role === 'admin';

  const [tripsRes, passengersRes, settingsRes, seqRes, usersRes, listsRes, holdsRes] = await Promise.all([
    query(`
      SELECT t.*, COUNT(p.id) AS passenger_count, COALESCE(u.username, u.name) AS creator_name, u.initials AS creator_initials, COALESCE(le.username, le.name) AS editor_name
      FROM trips t
      LEFT JOIN passengers p ON p.trip_id = t.id
      LEFT JOIN users u ON u.id = t.created_by
      LEFT JOIN users le ON le.id = t.last_edited_by
      GROUP BY t.id, u.username, u.name, u.initials, le.username, le.name
      ORDER BY t.created_at DESC
    `),
    query(`
      SELECT p.*, COALESCE(pic.username, pic.name) AS pic_name
      FROM passengers p
      LEFT JOIN users pic ON pic.id = p.pic_id
      ORDER BY p.added_at DESC
    `),
    query('SELECT data FROM app_settings WHERE id = 1'),
    query('SELECT last_value, is_called FROM trip_seq'),
    isAdmin
      ? query('SELECT * FROM users WHERE is_active = true ORDER BY created_at')
      : Promise.resolve({ rows: [] }),
    query('SELECT * FROM list_items ORDER BY kind, lower(country), lower(name)'),
    query("SELECT id, title, to_char(start_date,'YYYY-MM-DD') AS start_date, to_char(end_date,'YYYY-MM-DD') AS end_date, note FROM calendar_holds ORDER BY start_date"),
  ]);

  const { last_value, is_called } = seqRes.rows[0];
  const nextNumber = is_called ? Number(last_value) + 1 : Number(last_value);

  res.json({
    trips: tripsRes.rows.map((r) => ({
      id: r.id, seq: r.seq, name: r.name, type: r.type, destination: r.destination, route: r.route || '', reference: r.reference || '',
      startDate: r.start_date, endDate: r.end_date, status: r.status, history: r.history,
      createdAt: r.created_at, createdByName: r.creator_name || null, createdByInitials: r.creator_initials || null,
      lastEditedByName: r.editor_name || null, lastEditedAt: r.last_edited_at || null,
      passengerCount: Number(r.passenger_count), publicToken: r.public_token,
      opsStatus: r.ops_status || 'Pending Ops',
      opsReason: r.ops_reason || null, opsReasonBy: r.ops_reason_by || null, opsReasonAt: r.ops_reason_at || null,
      opsChecklist: r.ops_checklist || {},
    })),
    passengers: passengersRes.rows.map((r) => ({
      id: r.id, tripId: r.trip_id, name: r.name, dob: r.dob, phone: r.phone,
      idNumber: r.id_number, medicalCondition: r.medical_condition, passportNumber: r.passport_number, passportExpiry: r.passport_expiry,
      amount: Number(r.amount), depositAmount: Number(r.deposit_amount), balancePaid: Number(r.balance_paid), payments: Array.isArray(r.payments) ? r.payments : [], addons: Array.isArray(r.addons) ? r.addons : [], addonsTotal: Number(r.addons_total || 0), paymentStatus: r.payment_status,
      ticketPurchaser: r.ticket_purchaser, ticketStatus: r.ticket_status, airline: r.airline, bookingReference: r.booking_reference,
      picName: r.pic_name || null, notes: r.notes, groupName: r.group_name || '', groupType: r.group_type || '', submittedAt: r.submitted_at, addedAt: r.added_at,
    })),
    holds: holdsRes.rows.map((h) => ({ id: h.id, title: h.title, startDate: h.start_date, endDate: h.end_date, note: h.note || '' })),
    lists: listsRes.rows.map((r) => ({ id: r.id, kind: r.kind, country: r.country, name: r.name, city: r.city, shortName: r.short_name || '' })),
    settings: { ...(settingsRes.rows[0]?.data || {}), runningNumber: is_called ? Number(last_value) : 0, nextNumber },
    users: isAdmin
      ? usersRes.rows.map((u) => ({ id: u.id, name: u.username || u.name, username: u.username || null, fullName: u.name, initials: u.initials || null, email: u.email, role: u.role, isTemp: u.is_temp, mustChangePassword: !!u.must_change_password, createdAt: u.created_at, lastLoginAt: u.last_login_at || null }))
      : undefined,
  });
}));

module.exports = router;
