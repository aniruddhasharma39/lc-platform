import { Router } from 'express';
import crypto from 'crypto';
import bcrypt from 'bcrypt';
import { z } from 'zod';
import multer from 'multer';
import { prisma } from '../lib/prisma';
import { authenticate, ensureGateAccess } from '../middleware/auth';
import { sendPushToUserId } from '../lib/pushService';
import { DEFAULT_3_SHIFT_CONFIG } from './shifts';
import {
  isDeveloperUser,
  getDesignationConfig,
  buildUserGateWhereClause,
  verifyGateAccess,
  resolveGateAlertRecipients,
} from '../lib/railwayHierarchy';
import { analyzeRosterChartWithGemini } from '../lib/geminiRosterService';
import { getISTDateString, getISTDayOfWeek } from '../lib/timeUtils';

export const ROSTER_PUBLISH_EVENTS_KEY = 'RECENT_ROSTER_PUBLISH_EVENTS';

export interface RosterPublishEventRecord {
  id: string;
  gateId: number | null;
  gateLabel: string;
  periodLabel: string;
  assignmentCount: number;
  publisherId: number;
  publisherName: string;
  targetUserIds: number[];
  assignedGatemanIds: number[];
  publishedAt: string;
}

async function recordRosterPublishEvent(ev: RosterPublishEventRecord): Promise<void> {
  try {
    const existing = await prisma.appSetting.findUnique({ where: { key: ROSTER_PUBLISH_EVENTS_KEY } });
    let list: RosterPublishEventRecord[] = [];
    if (existing?.value) {
      const parsed = JSON.parse(existing.value);
      if (Array.isArray(parsed)) list = parsed;
    }
    const cutoffMs = Date.now() - 7 * 24 * 60 * 60 * 1000;
    const pruned = list.filter((item) => {
      const t = item?.publishedAt ? new Date(item.publishedAt).getTime() : 0;
      return t >= cutoffMs;
    });
    const nextList = [ev, ...pruned].slice(0, 30);
    await prisma.appSetting.upsert({
      where: { key: ROSTER_PUBLISH_EVENTS_KEY },
      update: { value: JSON.stringify(nextList) },
      create: { key: ROSTER_PUBLISH_EVENTS_KEY, value: JSON.stringify(nextList) },
    });
  } catch (err: any) {
    console.warn('[ROSTER PUBLISH EVENT ERROR]', err?.message || err);
  }
}

async function notifyRosterPublishedPush(params: {
  gateIds: number[];
  assignedUserIds: number[];
  gateLabel: string;
  periodLabel: string;
  publisherId: number;
  publisherLabel: string;
  assignmentCount: number;
}): Promise<{ targetUsers: number; pushedCount: number; skippedNoToken: number }> {
  const { gateIds, assignedUserIds, gateLabel, periodLabel, publisherId, publisherLabel, assignmentCount } = params;
  const assignedSet = new Set(assignedUserIds.filter((id) => id > 0));
  const recipientSet = new Set<number>(assignedSet);

  for (const gid of Array.from(new Set(gateIds.filter((id) => id > 0)))) {
    try {
      const resolved = await resolveGateAlertRecipients(gid, prisma);
      for (const entry of resolved?.matchedUsers || []) {
        const uid = entry?.user?.id ?? (entry as any)?.id;
        if (uid && uid > 0) recipientSet.add(uid);
      }
      for (const pr of resolved?.pushRecipients || []) {
        if (pr?.userId > 0) recipientSet.add(pr.userId);
      }
    } catch (err: any) {
      console.warn(`[ROSTER PUSH] Failed resolving recipients for gate #${gid}:`, err?.message || err);
    }
  }

  // Always exclude publisher from push echo; In-App event still targets assigned gatemen + other supervisors
  const pushTargetIds = Array.from(recipientSet).filter((uid) => uid !== publisherId);
  const inAppTargetIds = Array.from(recipientSet).filter((uid) => uid !== publisherId || assignedSet.has(uid));

  await recordRosterPublishEvent({
    id: `${gateIds[0] || 0}_${Date.now()}`,
    gateId: gateIds.length === 1 ? gateIds[0] : null,
    gateLabel,
    periodLabel,
    assignmentCount,
    publisherId,
    publisherName: publisherLabel,
    targetUserIds: inAppTargetIds,
    assignedGatemanIds: Array.from(assignedSet),
    publishedAt: new Date().toISOString(),
  });

  if (pushTargetIds.length === 0) {
    return { targetUsers: 0, pushedCount: 0, skippedNoToken: 0 };
  }

  const usersWithTokens = await prisma.user.findMany({
    where: { id: { in: pushTargetIds }, status: 'APPROVED' },
    select: { id: true, fcmToken: true },
  });

  let pushedCount = 0;
  let skippedNoToken = 0;
  for (const u of usersWithTokens) {
    if (!u.fcmToken) {
      skippedNoToken++;
      continue;
    }
    try {
      const ok = await sendPushToUserId(u.id, {
        title: assignedSet.has(u.id) ? 'Your Duty Roster Published' : 'Gate Roster Published',
        body: `${gateLabel} (${periodLabel}) updated by ${publisherLabel}.`,
        data: { type: 'GATE_ROSTER', targetModule: 'duty-roster' },
      });
      if (ok) pushedCount++;
    } catch (err: any) {
      console.warn(`[ROSTER PUSH ERROR] Failed for user ${u.id}:`, err?.message || err);
    }
  }

  console.log(
    `📱 [ROSTER PUSH] ${gateLabel} (${periodLabel}): delivered ${pushedCount}/${usersWithTokens.length} (no FCM token: ${skippedNoToken})`
  );
  return { targetUsers: usersWithTokens.length, pushedCount, skippedNoToken };
}

const router = Router();
router.use(authenticate);

const upload = multer({
  storage: multer.memoryStorage(),
  limits: { fileSize: 15 * 1024 * 1024 }, // 15MB limit for high-res duty roster photos
});

export function getExamCompliance(expiryDate: Date | null): 'VALID' | 'DUE_SOON' | 'EXPIRED' | 'NOT_SET' {
  if (!expiryDate) return 'NOT_SET';
  const now = new Date();
  const diffMs = expiryDate.getTime() - now.getTime();
  const diffDays = Math.ceil(diffMs / (1000 * 60 * 60 * 24));
  if (diffDays < 0) return 'EXPIRED';
  if (diffDays <= 30) return 'DUE_SOON';
  return 'VALID';
}

/**
 * Validates whether the logged in user is authorized to create/edit duty rosters.
 * Primary: PWI (Permanent Way Inspector / JE P-Way)
 * Secondary: CPWI (Chief PWI / SSE P-Way Incharge)
 * System: Developer / Admin
 */
export function isRosterAuthor(user: any): boolean {
  if (!user) return false;
  if (isDeveloperUser(user)) return true;
  const role = (user.role || '').toUpperCase();
  const desig = (user.designation || '').toUpperCase();
  return (
    role === 'PWI' ||
    role === 'CPWI' ||
    role === 'DEVELOPER' ||
    role === 'ADMIN' ||
    desig.includes('PWI') ||
    desig.includes('PERMANENT WAY') ||
    desig.includes('SSE/P.WAY') ||
    desig.includes('JE/P.WAY')
  );
}

const publishRosterSchema = z.object({
  stationId: z.number().int(),
  date: z.string().regex(/^\d{4}-\d{2}-\d{2}$/, 'Date must be YYYY-MM-DD'),
  assignments: z.array(z.object({
    gateId: z.number().int(),
    shiftName: z.string().min(1),
    startTime: z.string().min(1),
    endTime: z.string().min(1),
    gatemanId: z.number().int(),
  })).min(1, 'At least one shift assignment is required'),
});

/**
 * GET /api/v1/roster
 * Fetches duty roster chart data for a station and date,
 * including gates, shift template, existing allocations, and eligible gatemen.
 */
router.get('/', async (req: any, res, next) => {
  try {
    let stationId = req.query.stationId ? parseInt(req.query.stationId, 10) : undefined;
    if (!stationId && req.user.stationId) {
      stationId = req.user.stationId;
    }

    // If still no stationId, check if the user has an assigned gate with a station
    if (!stationId) {
      const userGateWithStation = await prisma.userGate.findFirst({
        where: { userId: req.user.id, gate: { stationId: { not: null } } },
        include: { gate: { select: { stationId: true } } }
      });
      if (userGateWithStation?.gate?.stationId) {
        stationId = userGateWithStation.gate.stationId;
      }
    }

    // Default date to today in YYYY-MM-DD (IST-aware)
    let dateStr = req.query.date as string;
    if (!dateStr || !/^\d{4}-\d{2}-\d{2}$/.test(dateStr)) {
      dateStr = getISTDateString(new Date());
    }

    // Scoping for division/zone
    const desig = getDesignationConfig(req.user.designation || req.user.role);
    const isZonal = desig?.level === 'ZONAL' || req.user.division === 'All Divisions';

    let stationWhere: any = {};
    if (isZonal && req.user.zone) {
      stationWhere.zone = { equals: req.user.zone, mode: 'insensitive' };
    } else if (req.user.division && req.user.division !== 'All Divisions' && !isDeveloperUser(req.user)) {
      stationWhere.division = { equals: req.user.division, mode: 'insensitive' };
    }

    // Single source of truth: resolve accessible gates & stations via buildUserGateWhereClause
    const gateScopeWhere = await buildUserGateWhereClause(req.user, prisma);

    // Fetch station
    let station = null;
    if (stationId) {
      station = await prisma.station.findFirst({
        where: { id: stationId, gates: { some: gateScopeWhere } },
        select: { id: true, code: true, name: true, division: true, zone: true }
      });
    }

    if (!station) {
      // 1. Try first accessible station that HAS active LC gates in user's hierarchy
      station = await prisma.station.findFirst({
        where: { gates: { some: gateScopeWhere } },
        select: { id: true, code: true, name: true, division: true, zone: true },
        orderBy: { name: 'asc' }
      });

      if (station) stationId = station.id;
    }

    // Fetch ONLY stations in user's hierarchical jurisdiction that have accessible LC gates
    let stations = await prisma.station.findMany({
      where: { gates: { some: gateScopeWhere } },
      select: {
        id: true,
        code: true,
        name: true,
        division: true,
        zone: true,
        _count: { select: { gates: true } }
      },
      orderBy: [
        { name: 'asc' }
      ]
    });

    // Fetch LC gates strictly within user's hierarchical jurisdiction
    const gateWhere: any = stationId ? { AND: [{ stationId }, gateScopeWhere] } : gateScopeWhere;

    const gates = await prisma.lCGate.findMany({
      where: gateWhere,
      select: { id: true, lcNumber: true, locationName: true, stationId: true },
      orderBy: { lcNumber: 'asc' }
    });

    const gateIds = gates.map(g => g.id);

    // Fetch active shift configuration for station
    let shiftConfig = null;
    if (stationId) {
      const dbConfig = await prisma.gateShiftConfig.findFirst({
        where: { stationId, gateId: null },
        orderBy: { updatedAt: 'desc' }
      });
      if (dbConfig) {
        try {
          shiftConfig = {
            id: dbConfig.id,
            name: dbConfig.name,
            shifts: JSON.parse(dbConfig.shiftsJson),
            isDefault: false
          };
        } catch (_) {}
      }
    }
    if (!shiftConfig) {
      shiftConfig = {
        id: null,
        name: DEFAULT_3_SHIFT_CONFIG.name,
        shifts: DEFAULT_3_SHIFT_CONFIG.shifts,
        isDefault: true
      };
    }

    // Fetch existing roster allocations for these gates on target date
    const rosterEntries = gateIds.length > 0
      ? await prisma.gateDutyRoster.findMany({
          where: {
            gateId: { in: gateIds },
            date: dateStr
          },
          include: {
            gate: {
              select: { id: true, lcNumber: true, locationName: true }
            },
            gateman: {
              select: {
                id: true,
                fullName: true,
                mobile: true,
                email: true,
                pmeExpiryDate: true,
                rcExpiryDate: true
              }
            },
            createdBy: {
              select: { id: true, fullName: true, designation: true }
            }
          },
          orderBy: [{ gateId: 'asc' }, { startTime: 'asc' }]
        })
      : [];

    // Fetch active Gatemen and Restkeepers for duty allocation (scoped strictly to target station)
    const gatemenConditions: any[] = [
      { status: 'APPROVED' },
      {
        OR: [
          { role: { name: 'Gateman' } },
          { role: { name: 'Restkeeper' } },
          { designation: { contains: 'Gateman', mode: 'insensitive' } },
          { designation: { contains: 'Restkeeper', mode: 'insensitive' } },
        ]
      }
    ];

    if (stationId) {
      gatemenConditions.push({
        OR: [
          { stationId },
          { assignedGates: { some: { gate: { stationId } } } }
        ]
      });
    } else if (isZonal && req.user.zone) {
      gatemenConditions.push({
        OR: [
          { zone: { equals: req.user.zone, mode: 'insensitive' } },
          { station: { zone: { equals: req.user.zone, mode: 'insensitive' } } }
        ]
      });
    } else if (req.user.division && req.user.division !== 'All Divisions' && !isDeveloperUser(req.user)) {
      gatemenConditions.push({
        OR: [
          { division: { equals: req.user.division, mode: 'insensitive' } },
          { station: { division: { equals: req.user.division, mode: 'insensitive' } } }
        ]
      });
    }

    const gatemenUsers = await prisma.user.findMany({
      where: { AND: gatemenConditions },
      select: {
        id: true,
        fullName: true,
        mobile: true,
        email: true,
        stationId: true,
        pmeDate: true,
        pmeExpiryDate: true,
        pmeCertificateNo: true,
        rcDate: true,
        rcExpiryDate: true,
        rcInstitute: true,
        assignedGates: {
          select: { gateId: true }
        }
      },
      orderBy: { fullName: 'asc' }
    });

    const enrichedGatemen = gatemenUsers.map(gm => {
      const pmeStatus = getExamCompliance(gm.pmeExpiryDate);
      const rcStatus = getExamCompliance(gm.rcExpiryDate);
      return {
        ...gm,
        pmeStatus,
        rcStatus,
        isCompliant: pmeStatus === 'VALID' && rcStatus === 'VALID'
      };
    });

    res.json({
      station,
      stations,
      date: dateStr,
      shiftConfig,
      gates: gates.map(g => ({
        ...g,
        displayName: `Gate ${g.lcNumber}${g.locationName ? ` (${g.locationName})` : ''}`
      })),
      roster: rosterEntries.map(r => ({
        id: r.id,
        gateId: r.gateId,
        gateNumber: r.gate.lcNumber,
        gateLocation: r.gate.locationName,
        shiftName: r.shiftName,
        startTime: r.startTime,
        endTime: r.endTime,
        gatemanId: r.gatemanUserId,
        gatemanName: r.gateman.fullName,
        gatemanMobile: r.gateman.mobile,
        gatemanEmail: r.gateman.email,
        assignedBy: r.createdBy?.fullName,
        assignedAt: r.createdAt,
        notifiedAt: r.notifiedAt,
        pmeStatus: getExamCompliance(r.gateman.pmeExpiryDate),
        rcStatus: getExamCompliance(r.gateman.rcExpiryDate)
      })),
      gatemen: enrichedGatemen
    });
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/v1/roster/publish
 * Publishes duty roster allocations for a station/date, saves to database,
 * and sends email notifications to assigned Gatemen.
 */
router.post('/publish', async (req: any, res, next) => {
  try {
    if (!isRosterAuthor(req.user)) {
      return res.status(403).json({
        error: 'Forbidden: Roster charts can only be prepared by PWI primarily or CPWI.',
      });
    }

    const data = publishRosterSchema.parse(req.body);

    const results = [];
    const gatemenNotificationMap = new Map<number, Array<{
      gateNumber: string;
      locationName?: string;
      shiftName: string;
      startTime: string;
      endTime: string;
    }>>();

    // Fetch gate details & enforce strict hierarchical gate access for every gate in assignments
    const gateIds = Array.from(new Set(data.assignments.map(a => a.gateId)));
    for (const gId of gateIds) {
      if (!(await ensureGateAccess(req, res, gId))) return;
    }
    const gates = await prisma.lCGate.findMany({
      where: { id: { in: gateIds } },
      select: { id: true, stationId: true, division: true, zone: true, lcNumber: true, locationName: true, station: { select: { name: true, code: true, division: true } } }
    });
    if (gates.length !== gateIds.length) {
      return res.status(404).json({ error: 'One or more LC Gates not found' });
    }
    const gateMap = new Map(gates.map(g => [g.id, g]));

    // Fetch station details & enforce jurisdiction if non-developer
    const station = await prisma.station.findUnique({
      where: { id: data.stationId },
      select: { id: true, name: true, code: true, division: true, zone: true }
    });
    if (!station) {
      return res.status(404).json({ error: 'Station not found' });
    }
    if (!isDeveloperUser(req.user)) {
      const gateScopeWhere = await buildUserGateWhereClause(req.user, prisma);
      const accessibleStation = await prisma.station.findFirst({
        where: { id: data.stationId, gates: { some: gateScopeWhere } },
        select: { id: true }
      });
      if (!accessibleStation) {
        return res.status(403).json({ error: 'Forbidden: Station is outside your hierarchical jurisdiction' });
      }
    }
    const stationName = station ? `${station.name} (${station.code})` : 'Railway Station';

    for (const item of data.assignments) {
      const existingRoster = await prisma.gateDutyRoster.findFirst({
        where: {
          gateId: item.gateId,
          date: data.date,
          shiftName: item.shiftName,
        }
      });

      const rosterEntry = existingRoster
        ? await prisma.gateDutyRoster.update({
            where: { id: existingRoster.id },
            data: {
              startTime: item.startTime,
              endTime: item.endTime,
              gatemanUserId: item.gatemanId,
              createdById: req.user.id,
              stationId: data.stationId,
            }
          })
        : await prisma.gateDutyRoster.create({
            data: {
              gateId: item.gateId,
              stationId: data.stationId,
              date: data.date,
              shiftName: item.shiftName,
              startTime: item.startTime,
              endTime: item.endTime,
              gatemanUserId: item.gatemanId,
              createdById: req.user.id,
            }
          });
      results.push(rosterEntry);

      // Group by gateman for email notification
      const gateObj = gateMap.get(item.gateId);
      if (gateObj) {
        if (!gatemenNotificationMap.has(item.gatemanId)) {
          gatemenNotificationMap.set(item.gatemanId, []);
        }
        gatemenNotificationMap.get(item.gatemanId)!.push({
          gateNumber: `LC-${gateObj.lcNumber}`,
          locationName: gateObj.locationName || undefined,
          shiftName: item.shiftName,
          startTime: item.startTime,
          endTime: item.endTime
        });
      }
    }

    // Dispatch mobile push + persistent In-App notifications to assigned gatemen & supervisors
    const supervisorName = req.user.fullName || req.user.role || 'Supervisor';
    const notificationsSummary = await notifyRosterPublishedPush({
      gateIds,
      assignedUserIds: Array.from(gatemenNotificationMap.keys()),
      gateLabel: stationName,
      periodLabel: data.date,
      publisherId: req.user.id,
      publisherLabel: supervisorName,
      assignmentCount: results.length,
    });

    // Audit log
    await prisma.auditLog.create({
      data: {
        userId: req.user.id,
        action: 'PUBLISH_DUTY_ROSTER',
        details: `Published duty roster for station ${data.stationId} on ${data.date} with ${data.assignments.length} assignments.`
      }
    });

    res.json({
      success: true,
      message: `Duty roster published successfully for ${data.date}.`,
      count: results.length,
      notificationsSummary,
      roster: results
    });
  } catch (error) {
    next(error);
  }
});

function resolveRosterTimesFallback(shiftCode?: string | null, startTime?: string | null, endTime?: string | null): { startTime: string; endTime: string } {
  const s = (startTime || '').trim();
  const e = (endTime || '').trim();
  const c = (shiftCode || '').trim().toUpperCase();
  if (c === 'W/R' || c === 'N/R' || c === '-') {
    return { startTime: '00:00', endTime: '00:00' };
  }
  if (s && e && !(s === '00:00' && e === '00:00')) {
    return { startTime: s, endTime: e };
  }
  const known: Record<string, { startTime: string; endTime: string }> = {
    '06-14': { startTime: '06:00', endTime: '14:00' },
    '14-22': { startTime: '14:00', endTime: '22:00' },
    '22-06': { startTime: '22:00', endTime: '06:00' },
    '08-20': { startTime: '08:00', endTime: '20:00' },
    '20-08': { startTime: '20:00', endTime: '08:00' },
    '07-19': { startTime: '07:00', endTime: '19:00' },
    '19-24': { startTime: '19:00', endTime: '24:00' },
    '00-07': { startTime: '00:00', endTime: '07:00' },
    '09-17': { startTime: '09:00', endTime: '17:00' },
  };
  if (known[c]) return known[c];
  const m = c.match(/^(\d{1,2})(?::(\d{2}))?-(\d{1,2})(?::(\d{2}))?$/);
  if (m) {
    return {
      startTime: `${m[1].padStart(2, '0')}:${m[2] || '00'}`,
      endTime: `${m[3].padStart(2, '0')}:${m[4] || '00'}`,
    };
  }
  return { startTime: s || '07:00', endTime: e || '19:00' };
}

/**
 * GET /api/v1/roster/my-shifts
 * Allows Gatemen to view their assigned upcoming shifts, including shifts swapped to them.
 */
router.get('/my-shifts', async (req: any, res, next) => {
  try {
    const userId = req.user.id;
    const istNow = new Date(Date.now() + 330 * 60 * 1000);
    const todayStr = istNow.toISOString().split('T')[0];

    const specificShifts = await prisma.gateDutyRoster.findMany({
      where: {
        OR: [
          { gatemanUserId: userId },
          { activeGatemanUserId: userId }
        ],
        isPermanent: false,
        date: { gte: todayStr },
        NOT: { shiftCode: { in: ['W/R', 'N/R', '-'] } },
      },
      include: {
        gate: {
          select: { id: true, lcNumber: true, locationName: true, station: { select: { name: true, code: true } } }
        },
        createdBy: {
          select: { fullName: true, designation: true }
        },
        gateman: {
          select: { id: true, fullName: true, employeeId: true }
        },
        activeGateman: {
          select: { id: true, fullName: true, employeeId: true }
        },
        swapRequests: {
          where: { status: 'PENDING' },
          include: {
            receiver: { select: { id: true, fullName: true, employeeId: true } }
          }
        }
      },
      orderBy: [{ date: 'asc' }, { startTime: 'asc' }],
      take: 30
    });

    const permanentShifts = await prisma.gateDutyRoster.findMany({
      where: {
        OR: [
          { gatemanUserId: userId },
          { activeGatemanUserId: userId }
        ],
        isPermanent: true,
        NOT: { shiftCode: { in: ['W/R', 'N/R', '-'] } },
      },
      include: {
        gate: {
          select: { id: true, lcNumber: true, locationName: true, station: { select: { name: true, code: true } } }
        },
        createdBy: {
          select: { fullName: true, designation: true }
        },
        gateman: {
          select: { id: true, fullName: true, employeeId: true }
        },
        activeGateman: {
          select: { id: true, fullName: true, employeeId: true }
        },
        swapRequests: {
          where: { status: 'PENDING' },
          include: {
            receiver: { select: { id: true, fullName: true, employeeId: true } }
          }
        }
      }
    });

    const dayNames = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    const expandedShifts: any[] = [...specificShifts];

    if (permanentShifts.length > 0) {
      // Bug 1.6 fix: fetch all specific overrides for these gates so swapped/off overrides hide permanent fallback
      const permGateIds = Array.from(new Set(permanentShifts.map(p => p.gateId)));
      const gateOverrides = await prisma.gateDutyRoster.findMany({
        where: {
          gateId: { in: permGateIds },
          isPermanent: false,
          date: { gte: todayStr },
        },
        select: { gateId: true, date: true, shiftName: true, gatemanUserId: true },
      });

      for (let offset = 0; offset < 7; offset++) {
        const d = new Date(istNow);
        d.setUTCDate(istNow.getUTCDate() + offset);
        const dateStr = d.toISOString().split('T')[0];
        const dow = dayNames[d.getUTCDay()];

        for (const perm of permanentShifts) {
          if (perm.dayOfWeek !== dow) continue;
          const hasOverride =
            specificShifts.some(s => s.gateId === perm.gateId && s.date === dateStr) ||
            gateOverrides.some(o => o.gateId === perm.gateId && o.date === dateStr && (o.shiftName === perm.shiftName || o.gatemanUserId === perm.gatemanUserId));
          if (!hasOverride) {
            expandedShifts.push({
              ...perm,
              date: dateStr,
              swapRequests: (perm.swapRequests || []).filter((sr: any) => sr.date === dateStr || sr.date === 'PERMANENT'),
            });
          }
        }
      }
      expandedShifts.sort((a, b) => a.date.localeCompare(b.date) || a.startTime.localeCompare(b.startTime));
    }

    res.json({
      shifts: expandedShifts.slice(0, 30).map(s => {
        const isOriginalGateman = s.gatemanUserId === userId;
        const isActiveWorker = s.activeGatemanUserId ? s.activeGatemanUserId === userId : isOriginalGateman;
        const isSwappedAway = isOriginalGateman && s.isSwapped && s.activeGatemanUserId !== userId;
        const isSwappedToMe = !isOriginalGateman && s.activeGatemanUserId === userId;
        const pendingSwap = s.swapRequests && s.swapRequests.length > 0 ? s.swapRequests[0] : null;
        const times = resolveRosterTimesFallback(s.shiftCode, s.startTime, s.endTime);

        return {
          id: s.id,
          date: s.date,
          shiftName: s.shiftName,
          shiftCode: s.shiftCode,
          startTime: times.startTime,
          endTime: times.endTime,
          gateId: s.gateId,
          gateNumber: s.gate.lcNumber.startsWith('LC-') ? s.gate.lcNumber : `LC-${s.gate.lcNumber}`,
          locationName: s.gate.locationName,
          stationName: s.gate.station?.name || 'Assigned Station',
          assignedBy: s.createdBy?.fullName || 'PWI / CPWI',
          isSwapped: s.isSwapped,
          isSwappedAway,
          isSwappedToMe,
          isActiveWorker,
          originalGateman: s.gateman,
          activeGateman: s.activeGateman,
          pendingSwap: pendingSwap ? {
            id: pendingSwap.id,
            receiverName: pendingSwap.receiver?.fullName || 'Co-Gateman',
            receiverId: pendingSwap.receiverId,
            reason: pendingSwap.reason,
            createdAt: pendingSwap.createdAt
          } : null
        };
      })
    });
  } catch (error) {
    next(error);
  }
});

// =========================================================================
// GATEMAN DUTY SWAP & HANDOVER SYSTEM
// =========================================================================

/**
 * GET /api/v1/roster/gate-peers/:gateId
 * Retrieves only gatemen assigned to this specific LC gate for duty handover.
 */
router.get('/gate-peers/:gateId', async (req: any, res, next) => {
  try {
    const gateId = parseInt(req.params.gateId, 10);
    if (isNaN(gateId)) {
      return res.status(400).json({ error: 'Valid gateId parameter is required' });
    }
    if (!(await ensureGateAccess(req, res, gateId))) return;

    const userGates = await prisma.userGate.findMany({
      where: {
        gateId,
        userId: { not: req.user.id },
        user: {
          status: 'APPROVED',
          OR: [
            { role: { name: { in: ['Gateman', 'Restkeeper'] } } },
            { designation: { contains: 'Gateman', mode: 'insensitive' } },
            { designation: { contains: 'Restkeeper', mode: 'insensitive' } },
          ],
        },
      },
      include: {
        user: {
          select: {
            id: true,
            fullName: true,
            employeeId: true,
            designation: true,
            mobile: true,
            isFaceEnrolled: true
          }
        }
      }
    });

    const peers = userGates.map((ug: any) => ug.user).filter(Boolean);

    res.json({
      success: true,
      gateId,
      count: peers.length,
      peers
    });
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/v1/roster/swap-request
 * Creates an advance duty swap / handover request.
 */
router.post('/swap-request', async (req: any, res, next) => {
  try {
    const { rosterId, receiverId, reason, targetDate } = req.body;

    if (!rosterId || !receiverId) {
      return res.status(400).json({ error: 'rosterId and receiverId are required' });
    }

    const parsedRosterId = parseInt(rosterId, 10);
    const parsedReceiverId = parseInt(receiverId, 10);

    const roster = await prisma.gateDutyRoster.findUnique({
      where: { id: parsedRosterId },
      include: { gate: true, station: true, gateman: true }
    });

    if (!roster) {
      return res.status(404).json({ error: 'Duty roster record not found' });
    }

    // Verify requesting user is the current assigned worker or author
    const currentAssignee = roster.activeGatemanUserId || roster.gatemanUserId;
    if (currentAssignee !== req.user.id && !isRosterAuthor(req.user)) {
      return res.status(403).json({ error: 'You are not assigned to this duty roster.' });
    }

    if (parsedReceiverId === req.user.id) {
      return res.status(400).json({ error: 'Cannot swap shift with yourself.' });
    }

    // Verify receiver is assigned to this specific gate
    const isReceiverAssigned = await prisma.userGate.findFirst({
      where: {
        gateId: roster.gateId,
        userId: parsedReceiverId
      },
      include: { user: true }
    });

    if (!isReceiverAssigned) {
      return res.status(400).json({
        error: 'Security constraint: The selected substitute is not officially assigned to this LC gate.'
      });
    }

    // Prevent duplicate pending swap requests for same shift
    const existingPending = await prisma.shiftSwapRequest.findFirst({
      where: {
        rosterId: roster.id,
        status: 'PENDING'
      }
    });

    if (existingPending) {
      return res.status(400).json({
        error: 'A pending swap request is already active for this shift. Please cancel it before sending a new one.'
      });
    }

    const swapRequest = await prisma.shiftSwapRequest.create({
      data: {
        requesterId: req.user.id,
        receiverId: parsedReceiverId,
        rosterId: roster.id,
        gateId: roster.gateId,
        stationId: roster.stationId,
        date: (targetDate && /^\d{4}-\d{2}-\d{2}$/.test(String(targetDate))) ? String(targetDate) : roster.date,
        shiftName: roster.shiftName,
        reason: (reason || 'Mutual Duty Handover').trim(),
        status: 'PENDING'
      },
      include: {
        requester: { select: { id: true, fullName: true, employeeId: true } },
        receiver: { select: { id: true, fullName: true, employeeId: true } },
        gate: { select: { id: true, lcNumber: true, locationName: true } }
      }
    });

    res.json({
      success: true,
      message: `Duty swap request sent to ${isReceiverAssigned.user.fullName}. Once accepted, it takes effect immediately.`,
      swapRequest
    });
  } catch (error) {
    next(error);
  }
});

/**
 * GET /api/v1/roster/swap-requests/my
 * Fetches all incoming and outgoing swap requests for the logged-in gateman.
 */
router.get('/swap-requests/my', async (req: any, res, next) => {
  try {
    const userId = req.user.id;

    const incoming = await prisma.shiftSwapRequest.findMany({
      where: { receiverId: userId },
      include: {
        requester: { select: { id: true, fullName: true, employeeId: true, designation: true, mobile: true } },
        gate: { select: { id: true, lcNumber: true, locationName: true } },
        station: { select: { id: true, name: true, code: true } },
        roster: true
      },
      orderBy: { createdAt: 'desc' },
      take: 20
    });

    const outgoing = await prisma.shiftSwapRequest.findMany({
      where: { requesterId: userId },
      include: {
        receiver: { select: { id: true, fullName: true, employeeId: true, designation: true, mobile: true } },
        gate: { select: { id: true, lcNumber: true, locationName: true } },
        station: { select: { id: true, name: true, code: true } },
        roster: true
      },
      orderBy: { createdAt: 'desc' },
      take: 20
    });

    res.json({
      success: true,
      incoming,
      outgoing
    });
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/v1/roster/swap-requests/:id/respond
 * Receiver accepts or declines a duty swap request.
 * If accepted: Takes effect immediately!
 */
router.post('/swap-requests/:id/respond', async (req: any, res, next) => {
  try {
    const swapId = parseInt(req.params.id, 10);
    const { action } = req.body;

    if (!['ACCEPT', 'DECLINE'].includes(action)) {
      return res.status(400).json({ error: 'Action must be ACCEPT or DECLINE' });
    }

    const swap = await prisma.shiftSwapRequest.findUnique({
      where: { id: swapId },
      include: {
        roster: true,
        requester: { select: { fullName: true, employeeId: true } },
        gate: true
      }
    });

    if (!swap) {
      return res.status(404).json({ error: 'Swap request not found' });
    }

    if (swap.receiverId !== req.user.id) {
      return res.status(403).json({ error: 'You are not the designated recipient of this swap request.' });
    }

    if (swap.status !== 'PENDING') {
      return res.status(400).json({ error: `Swap request is already ${swap.status.toLowerCase()}.` });
    }

    if (action === 'ACCEPT') {
      if (swap.roster?.isPermanent) {
        // Bug 1.6 fix: for permanent shifts, materialize a date-specific override instead of
        // mutating the permanent row (which would swap ALL 52 weeks permanently)
        const targetDate = swap.date !== 'PERMANENT' ? swap.date : getISTDateString(new Date());
        await prisma.$transaction([
          prisma.shiftSwapRequest.update({
            where: { id: swap.id },
            data: { status: 'ACCEPTED', acceptedAt: new Date() }
          }),
          prisma.gateDutyRoster.create({
            data: {
              gateId: swap.roster.gateId,
              stationId: swap.roster.stationId,
              date: targetDate,
              shiftName: swap.shiftName,
              startTime: swap.roster.startTime,
              endTime: swap.roster.endTime,
              shiftCode: swap.roster.shiftCode,
              weekStartDate: targetDate,
              dayOfWeek: swap.roster.dayOfWeek,
              gatemanUserId: swap.roster.gatemanUserId,
              activeGatemanUserId: req.user.id,
              isSwapped: true,
              isPermanent: false,
              createdById: swap.roster.createdById || req.user.id,
            }
          })
        ]);
      } else {
        // Immediate peer activation for non-permanent shifts: update swap status and roster active assignee
        await prisma.$transaction([
          prisma.shiftSwapRequest.update({
            where: { id: swap.id },
            data: {
              status: 'ACCEPTED',
              acceptedAt: new Date()
            }
          }),
          prisma.gateDutyRoster.update({
            where: { id: swap.rosterId },
            data: {
              activeGatemanUserId: req.user.id,
              isSwapped: true
            }
          })
        ]);
      }

      return res.json({
        success: true,
        message: `Duty swap accepted! You are now assigned to ${swap.shiftName} on ${swap.date} at LC-${swap.gate.lcNumber}.`
      });
    } else {
      await prisma.shiftSwapRequest.update({
        where: { id: swap.id },
        data: {
          status: 'DECLINED',
          declinedAt: new Date()
        }
      });

      return res.json({
        success: true,
        message: 'Duty swap request declined.'
      });
    }
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/v1/roster/swap-requests/:id/cancel
 * Allows requester to cancel their own pending swap request.
 */
router.post('/swap-requests/:id/cancel', async (req: any, res, next) => {
  try {
    const swapId = parseInt(req.params.id, 10);

    const swap = await prisma.shiftSwapRequest.findUnique({
      where: { id: swapId }
    });

    if (!swap) {
      return res.status(404).json({ error: 'Swap request not found' });
    }

    if (swap.requesterId !== req.user.id) {
      return res.status(403).json({ error: 'You are not authorized to cancel this request.' });
    }

    if (swap.status !== 'PENDING') {
      return res.status(400).json({ error: `Cannot cancel a request that is already ${swap.status.toLowerCase()}.` });
    }

    await prisma.shiftSwapRequest.update({
      where: { id: swap.id },
      data: {
        status: 'CANCELLED',
        cancelledAt: new Date()
      }
    });

    res.json({
      success: true,
      message: 'Duty swap request cancelled.'
    });
  } catch (error) {
    next(error);
  }
});

// =========================================================================
// WEEKLY ROSTER ENGINE (Mirroring Official LC-91 Indian Railways Chart)
// =========================================================================

const publishWeeklySchema = z.object({
  gateId: z.number().int(),
  weekStartDate: z.string(),
  mode: z.enum(['PERMANENT', 'SPECIFIC_WEEK', 'RESET']).optional().default('SPECIFIC_WEEK'),
  overwriteConfirmed: z.boolean().optional().default(false),
  periodType: z.string().optional(),
  targetDates: z.array(z.string()).optional(),
  assignments: z.array(z.object({
    gatemanId: z.number().int().optional(),
    gatemanUserId: z.number().int().optional(),
    dayOfWeek: z.string().optional(),
    date: z.string().optional(),
    shiftCode: z.string().optional(), // "06-14", "14-22", "22-06", "08-20", "20-08", "W/R", "N/R", "-"
    startTime: z.string().default('07:00').optional(),
    endTime: z.string().default('19:00').optional(),
    shiftName: z.string().optional(),
    isSplitShift: z.boolean().optional().default(false),
    secondaryStart: z.string().optional().nullable(),
    secondaryEnd: z.string().optional().nullable(),
  })).optional().default([]),
});

/**
 * GET /api/v1/roster/weekly
 * Fetches the 7-day Weekly Duty Roster Matrix for an LC Gate.
 * Returns staff rows with 7-day schedule chips (07-19, 19-24, 00-07, W/R, N/R, -)
 * and PWI / CPWI endorsement metadata.
 */
router.get('/weekly', async (req: any, res, next) => {
  try {
    const gateId = req.query.gateId ? parseInt(req.query.gateId as string, 10) : undefined;
    if (!gateId) {
      return res.status(400).json({ error: 'gateId query parameter is required (e.g. ?gateId=91)' });
    }

    const gate = await prisma.lCGate.findUnique({
      where: { id: gateId },
      include: {
        station: { select: { id: true, name: true, code: true, division: true, zone: true } },
      },
    });

    if (!gate) {
      return res.status(404).json({ error: 'LC Gate not found' });
    }
    if (!(await ensureGateAccess(req, res, gateId))) return;
    let shiftConfig: any = null;
    const dbConfig = await prisma.gateShiftConfig.findFirst({
      where: {
        OR: [
          { gateId },
          ...(gate.stationId ? [{ stationId: gate.stationId, gateId: null }] : [])
        ]
      },
      orderBy: [
        { gateId: 'desc' },
        { updatedAt: 'desc' }
      ]
    });

    if (dbConfig) {
      try {
        shiftConfig = {
          id: dbConfig.id,
          name: dbConfig.name,
          shifts: JSON.parse(dbConfig.shiftsJson),
          isDefault: false
        };
      } catch (_) {}
    }

    if (!shiftConfig) {
      shiftConfig = {
        id: null,
        name: DEFAULT_3_SHIFT_CONFIG.name,
        shifts: DEFAULT_3_SHIFT_CONFIG.shifts,
        isDefault: true
      };
    }

    // Determine week dates (Sunday through Saturday)
    let weekStartDateStr = req.query.weekStartDate as string;
    let startDate: Date;
    if (weekStartDateStr && /^\d{4}-\d{2}-\d{2}$/.test(weekStartDateStr)) {
      startDate = new Date(weekStartDateStr + 'T00:00:00Z');
    } else {
      // Bug 1.3 fix: compute default weekStartDate in IST to avoid off-by-one between 00:00–05:29 IST
      const istNow = new Date(Date.now() + 5.5 * 3600000);
      const day = istNow.getUTCDay(); // 0 = Sunday in IST
      const startDateIst = new Date(istNow);
      startDateIst.setUTCDate(istNow.getUTCDate() - day);
      startDate = new Date(startDateIst.toISOString().split('T')[0] + 'T00:00:00Z');
      weekStartDateStr = startDateIst.toISOString().split('T')[0];
    }

    const dayNames = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
    const weekDays = dayNames.map((name, idx) => {
      const d = new Date(startDate);
      d.setUTCDate(startDate.getUTCDate() + idx);
      return {
        dayOfWeek: name,
        date: d.toISOString().split('T')[0],
      };
    });

    const weekDates = weekDays.map(w => w.date);

    // Fetch assigned Gatemen and Restkeepers for this gate (exclude supervisors, PWI, station masters)
    const assignedUserGates = await prisma.userGate.findMany({
      where: {
        gateId,
        user: {
          status: 'APPROVED',
          OR: [
            { role: { name: { in: ['Gateman', 'Restkeeper'] } } },
            { designation: { contains: 'Gateman', mode: 'insensitive' } },
            { designation: { contains: 'Restkeeper', mode: 'insensitive' } },
          ],
        },
      },
      include: {
        user: {
          select: {
            id: true,
            fullName: true,
            employeeId: true,
            mobile: true,
            email: true,
            designation: true,
            pmeExpiryDate: true,
            rcExpiryDate: true,
            role: { select: { name: true } },
          },
        },
      },
      orderBy: { user: { fullName: 'asc' } },
    });

    let staffList = assignedUserGates.map(ug => ug.user);

    // If fewer than 3 staff members assigned, fetch additional available Gatemen/Restkeepers strictly from THIS gate's station
    // who are not explicitly assigned to another LC gate
    if (staffList.length < 3 && gate.stationId) {
      const additionalStaff = await prisma.user.findMany({
        where: {
          stationId: gate.stationId,
          status: 'APPROVED',
          OR: [
            { role: { name: { in: ['Gateman', 'Restkeeper'] } } },
            { designation: { contains: 'Gateman', mode: 'insensitive' } },
            { designation: { contains: 'Restkeeper', mode: 'insensitive' } },
          ],
          id: { notIn: staffList.map(s => s.id) },
          assignedGates: {
            none: {
              gateId: { not: gateId }
            }
          }
        },
        select: {
          id: true,
          fullName: true,
          employeeId: true,
          mobile: true,
          email: true,
          designation: true,
          pmeExpiryDate: true,
          rcExpiryDate: true,
          role: { select: { name: true } },
        },
        take: 3 - staffList.length,
      });
      staffList = [...staffList, ...additionalStaff];
    }

    // 1. Fetch specific date overrides for this week (skipped when viewing pure Yearly Master Cycle)
    const pureMasterMode = String(req.query.mode || '').toUpperCase() === 'PERMANENT';
    const specificEntries = pureMasterMode
      ? []
      : await prisma.gateDutyRoster.findMany({
          where: {
            gateId,
            date: { in: weekDates },
            isPermanent: false,
          },
          include: {
            gateman: { select: { id: true, fullName: true, employeeId: true } },
            createdBy: { select: { id: true, fullName: true, designation: true } },
          },
        });

    // 2. Fetch permanent master cycle entries for this gate (repeats across all 52 weeks)
    const permanentEntries = await prisma.gateDutyRoster.findMany({
      where: {
        gateId,
        isPermanent: true,
      },
      include: {
        gateman: { select: { id: true, fullName: true, employeeId: true } },
        createdBy: { select: { id: true, fullName: true, designation: true } },
      },
    });

    // 2b. Ensure station Restkeepers AND anyone explicitly rostered in specificEntries/permanentEntries
    // (even if their primary UserGate is another gate at the station) are always included in the matrix
    const existingIds = new Set(staffList.map(s => s.id));
    const rosteredIds = new Set<number>();
    for (const e of [...specificEntries, ...permanentEntries]) {
      if (e.gatemanUserId && !existingIds.has(e.gatemanUserId)) rosteredIds.add(e.gatemanUserId);
      if (e.activeGatemanUserId && !existingIds.has(e.activeGatemanUserId)) rosteredIds.add(e.activeGatemanUserId);
    }

    const extraStaff = await prisma.user.findMany({
      where: {
        OR: [
          ...(rosteredIds.size > 0 ? [{ id: { in: Array.from(rosteredIds) } }] : []),
          ...(gate.stationId ? [{
            stationId: gate.stationId,
            status: 'APPROVED',
            id: { notIn: Array.from(existingIds) },
            OR: [
              { role: { name: 'Restkeeper' } },
              { designation: { contains: 'Restkeeper', mode: 'insensitive' as const } },
            ],
          }] : []),
        ],
      },
      select: {
        id: true,
        fullName: true,
        employeeId: true,
        mobile: true,
        email: true,
        designation: true,
        pmeExpiryDate: true,
        rcExpiryDate: true,
        role: { select: { name: true } },
      },
      orderBy: { fullName: 'asc' },
    });

    for (const es of extraStaff) {
      if (!existingIds.has(es.id)) {
        staffList.push(es);
        existingIds.add(es.id);
      }
    }

    // 3. Build staff 7-day matrix dynamically (2-tier fallback: Specific override takes precedence, else Permanent Master Cycle)
    const matrix = staffList.map(staff => {
      const schedule: Record<string, any> = {};

      for (const wd of weekDays) {
        // Priority 1: Check for date-specific override
        const overrideEntry = specificEntries.find(e => e.gatemanUserId === staff.id && e.date === wd.date);
        if (overrideEntry) {
          schedule[wd.dayOfWeek] = {
            id: overrideEntry.id,
            date: overrideEntry.date,
            shiftCode: overrideEntry.shiftCode || (overrideEntry.startTime && overrideEntry.endTime ? `${overrideEntry.startTime.slice(0, 2)}-${overrideEntry.endTime.slice(0, 2)}` : '07-19'),
            shiftName: overrideEntry.shiftName,
            startTime: overrideEntry.startTime,
            endTime: overrideEntry.endTime,
            isSplitShift: overrideEntry.isSplitShift,
            secondaryStart: overrideEntry.secondaryStart,
            secondaryEnd: overrideEntry.secondaryEnd,
            isOverride: true,
            source: 'SPECIFIC_OVERRIDE',
          };
          continue;
        }

        // Priority 2: Check for permanent standing master cycle
        const permEntry = permanentEntries.find(e => e.gatemanUserId === staff.id && e.dayOfWeek === wd.dayOfWeek);
        if (permEntry) {
          schedule[wd.dayOfWeek] = {
            id: permEntry.id,
            date: wd.date,
            shiftCode: permEntry.shiftCode || (permEntry.startTime && permEntry.endTime ? `${permEntry.startTime.slice(0, 2)}-${permEntry.endTime.slice(0, 2)}` : '07-19'),
            shiftName: permEntry.shiftName,
            startTime: permEntry.startTime,
            endTime: permEntry.endTime,
            isSplitShift: permEntry.isSplitShift,
            secondaryStart: permEntry.secondaryStart,
            secondaryEnd: permEntry.secondaryEnd,
            isOverride: false,
            source: 'PERMANENT_CYCLE',
          };
          continue;
        }

        // Priority 3: Not assigned
        schedule[wd.dayOfWeek] = {
          id: null,
          date: wd.date,
          shiftCode: '-',
          shiftName: 'Off / Not Assigned',
          startTime: '07:00',
          endTime: '19:00',
          isSplitShift: false,
          isOverride: false,
          source: 'UNASSIGNED',
        };
      }

      return {
        userId: staff.id,
        fullName: staff.fullName,
        employeeId: staff.employeeId,
        designation: staff.designation || staff.role?.name || 'Gateman',
        isRestkeeper: staff.role?.name === 'Restkeeper' || (staff.designation || '').toLowerCase().includes('restkeeper'),
        pmeStatus: getExamCompliance(staff.pmeExpiryDate),
        rcStatus: getExamCompliance(staff.rcExpiryDate),
        schedule,
      };
    });

    // Endorsement sign-off metadata
    const lastEntry = specificEntries[0] || permanentEntries[0];
    const preparedByName = lastEntry?.createdBy
      ? `${lastEntry.createdBy.fullName} (${lastEntry.createdBy.designation || 'PWI'})`
      : 'वरिष्ठ/कनिष्ठ सेक्शन इंजीनियर (SSE/JE P.WAY INCHARGE)';

    return res.json({
      success: true,
      gate: {
        id: gate.id,
        lcNumber: gate.lcNumber,
        locationName: gate.locationName,
        stationId: gate.stationId,
        stationName: gate.station ? `${gate.station.name} (${gate.station.code})` : 'N/A',
        division: gate.station?.division || 'Central Railway',
      },
      station: gate.station,
      shiftConfig,
      weekStartDate: weekStartDateStr,
      weekEndDate: weekDates[6],
      days: weekDays,
      matrix,
      signOff: {
        preparedByTitle: 'वरिष्ठ सेक्शन इंजीनियर (रेलवे - ट्रैक), प्रभार (SSE/P.WAY INCHARGE)',
        preparedByName,
        approvedByTitle: 'सहायक मंडल इंजीनियर (Assistant Divisional Engineer / CPWI)',
        approvedByName: 'ADEN / CPWI Section Incharge',
      },
      canEdit: isRosterAuthor(req.user),
      hasPermanentRoster: permanentEntries.length > 0,
      overridesCount: specificEntries.length,
      hasOverridesThisWeek: specificEntries.length > 0,
    });
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/v1/roster/publish-weekly
 * Publishes/updates 7-day Weekly Gate Duty Roster for an LC Gate.
 * Enforces strict PWI (Primary) & CPWI (Secondary/Section) authoring permission.
 */
router.post('/publish-weekly', async (req: any, res, next) => {
  try {
    if (!isRosterAuthor(req.user)) {
      return res.status(403).json({
        error: 'Forbidden: Weekly roster charts can only be prepared by PWI primarily or CPWI.',
      });
    }

    const data = publishWeeklySchema.parse(req.body);

    const gate = await prisma.lCGate.findUnique({
      where: { id: data.gateId },
      include: { station: true },
    });

    if (!gate) {
      return res.status(404).json({ error: 'LC Gate not found' });
    }
    if (!(await ensureGateAccess(req, res, data.gateId))) return;

    const stationId = gate.stationId || 1;
    const mode = data.mode || 'SPECIFIC_WEEK';

    if (mode !== 'RESET') {
      const validCount = (data.assignments || []).filter((a) => a.shiftCode && a.shiftCode !== '-').length;
      if (validCount === 0) {
        return res.status(400).json({
          error: 'Cannot publish an empty roster. Please add at least one Gateman and assign shifts.',
        });
      }
    }

    // Collect target dates for conflict detection, cleanup, and publishing
    let targetDates: string[] = [];
    if (data.targetDates && Array.isArray(data.targetDates) && data.targetDates.length > 0) {
      targetDates = Array.from(new Set(data.targetDates));
    } else if (data.assignments && data.assignments.length > 0) {
      targetDates = Array.from(new Set(data.assignments.map(a => a.date).filter(Boolean) as string[]));
    }

    if (targetDates.length === 0) {
      const startDate = new Date(data.weekStartDate + 'T00:00:00Z');
      targetDates = [0, 1, 2, 3, 4, 5, 6].map(i => {
        const d = new Date(startDate);
        d.setUTCDate(startDate.getUTCDate() + i);
        return d.toISOString().split('T')[0];
      });
    }

    // -------------------------------------------------------------
    // QUESTION 1 (OPTION A): Overwrite Confirmation Check
    // -------------------------------------------------------------
    if (mode !== 'RESET' && !data.overwriteConfirmed && targetDates.length > 0 && targetDates[0] !== 'PERMANENT') {
      const existingCount = await prisma.gateDutyRoster.count({
        where: {
          gateId: data.gateId,
          date: { in: targetDates },
          isPermanent: false,
        },
      });

      if (existingCount > 0) {
        return res.status(409).json({
          conflict: true,
          existingCount,
          conflictDates: targetDates,
          message: `Existing shifts (${existingCount} assignments across ${targetDates.length} day(s)) found for these dates. Overwrite and update with the newly scanned chart?`,
        });
      }
    }

    // -------------------------------------------------------------
    // MODE: RESET (Revert specific week back to Permanent Master Cycle)
    // -------------------------------------------------------------
    if (mode === 'RESET') {
      const deleted = await prisma.gateDutyRoster.deleteMany({
        where: {
          gateId: data.gateId,
          date: { in: targetDates },
          isPermanent: false,
        },
      });

      await prisma.auditLog.create({
        data: {
          userId: req.user.id,
          action: 'RESET_WEEKLY_ROSTER',
          details: `Reset period ${data.weekStartDate} for LC Gate ${gate.lcNumber} to Permanent Master Roster (removed ${deleted.count} overrides) by ${req.user.role}`,
        },
      });

      return res.json({
        success: true,
        mode: 'RESET',
        message: `Period ${data.weekStartDate} has been reset to follow the Permanent Master Roster cycle.`,
        clearedCount: deleted.count,
      });
    }

    const results = [];

    // -------------------------------------------------------------
    // MODE: PERMANENT (Sets 52-week recurring Master Cycle OR full-year dated ABC matrix)
    // -------------------------------------------------------------
    if (mode === 'PERMANENT') {
      const concreteDatedItems = data.assignments.filter(
        (a) => a.date && /^\d{4}-\d{2}-\d{2}$/.test(a.date)
      );

      if (concreteDatedItems.length > 0) {
        const concreteDates = Array.from(
          new Set(concreteDatedItems.map((a) => a.date as string))
        );

        await prisma.gateDutyRoster.deleteMany({
          where: {
            gateId: data.gateId,
            date: { in: concreteDates },
            isPermanent: false,
          },
        });

        const bulkRows: any[] = [];
        for (const item of concreteDatedItems) {
          if (item.shiftCode === '-') continue;
          const targetUserId = item.gatemanId ?? item.gatemanUserId ?? 0;
          if (!targetUserId) continue;

          const resolvedShiftName =
            item.shiftName ||
            (item.shiftCode === '06-14' ? 'Morning Shift (06:00 - 14:00)' :
             item.shiftCode === '14-22' ? 'Evening Shift (14:00 - 22:00)' :
             item.shiftCode === '22-06' ? 'Night Shift (22:00 - 06:00)' :
             item.shiftCode === '08-20' ? 'Day Shift (08:00 - 20:00)' :
             item.shiftCode === '20-08' ? 'Night Shift (20:00 - 08:00)' :
             item.shiftCode === '07-19' ? 'Day Shift (07:00 - 19:00)' :
             item.shiftCode === '19-24' ? 'Evening Shift (19:00 - 24:00)' :
             item.shiftCode === '00-07' ? 'Night Shift (00:00 - 07:00)' :
             item.shiftCode === 'W/R' ? 'Weekly Rest (W/R)' :
             item.shiftCode === 'N/R' ? 'Night Rest (N/R)' : `Shift ${item.shiftCode}`);

          const resolvedTimes = resolveRosterTimesFallback(item.shiftCode, item.startTime, item.endTime);

          bulkRows.push({
            gateId: data.gateId,
            stationId,
            date: item.date as string,
            shiftName: resolvedShiftName,
            startTime: resolvedTimes.startTime,
            endTime: resolvedTimes.endTime,
            gatemanUserId: targetUserId,
            createdById: req.user.id,
            weekStartDate: data.weekStartDate || concreteDates[0],
            dayOfWeek: item.dayOfWeek,
            shiftCode: item.shiftCode,
            isPermanent: false,
            isSplitShift: item.isSplitShift || false,
            secondaryStart: item.secondaryStart || null,
            secondaryEnd: item.secondaryEnd || null,
          });
        }

        if (bulkRows.length > 0) {
          await prisma.gateDutyRoster.createMany({
            data: bulkRows,
            skipDuplicates: true,
          });
        }

        await prisma.auditLog.create({
          data: {
            userId: req.user.id,
            action: 'PUBLISH_ANNUAL_ROSTER',
            details: `Published ${bulkRows.length} dated shifts across ${concreteDates.length} day(s) for LC Gate ${gate.lcNumber} by ${req.user.role}`,
          },
        });

        const cleanGateLabel = gate.lcNumber.toUpperCase().startsWith('LC-') ? gate.lcNumber : `LC-${gate.lcNumber}`;
        const notificationsSummary = await notifyRosterPublishedPush({
          gateIds: [data.gateId],
          assignedUserIds: bulkRows.map(r => r.gatemanUserId),
          gateLabel: cleanGateLabel,
          periodLabel: `${concreteDates[0]} to ${concreteDates[concreteDates.length - 1]}`,
          publisherId: req.user.id,
          publisherLabel: req.user.fullName || req.user.role || 'Supervisor',
          assignmentCount: bulkRows.length,
        });

        return res.json({
          success: true,
          mode: 'SPECIFIC_WEEK',
          count: bulkRows.length,
          notificationsSummary,
          message: `Annual roster (${bulkRows.length} shifts across ${concreteDates.length} days) published successfully.`,
        });
      }

      // Clear old permanent entries for this gate so new master cycle cleanly replaces it
      await prisma.gateDutyRoster.deleteMany({
        where: {
          gateId: data.gateId,
          OR: [{ isPermanent: true }, { date: 'PERMANENT' }],
        },
      });

      const seenPermKeys = new Set<string>();
      for (const item of data.assignments) {
        if (item.shiftCode === '-') continue;

        const targetUserId = item.gatemanId ?? item.gatemanUserId ?? 0;
        if (!targetUserId) continue;

        // Bug 1.7 fix: use meaningful shiftName from shiftCode, not userId-suffixed key
        const permShiftName: string = (item.shiftName && item.shiftName.trim() && !item.shiftName.includes('_'))
          ? item.shiftName.trim()
          : (item.shiftCode && item.shiftCode !== '-' ? `${item.dayOfWeek || 'Shift'} (${item.shiftCode})` : (item.dayOfWeek || 'General Shift'));

        const dedupKey = `${targetUserId}::${permShiftName}`;
        if (seenPermKeys.has(dedupKey)) continue;
        seenPermKeys.add(dedupKey);

        const permTimes = resolveRosterTimesFallback(item.shiftCode, item.startTime, item.endTime);

        const permEntry = await prisma.gateDutyRoster.create({
          data: {
            gateId: data.gateId,
            stationId,
            date: 'PERMANENT',
            shiftName: permShiftName,
            startTime: permTimes.startTime,
            endTime: permTimes.endTime,
            gatemanUserId: targetUserId,
            createdById: req.user.id,
            weekStartDate: 'PERMANENT',
            dayOfWeek: item.dayOfWeek,
            shiftCode: item.shiftCode,
            isPermanent: true,
            isSplitShift: item.isSplitShift || false,
            secondaryStart: item.secondaryStart || null,
            secondaryEnd: item.secondaryEnd || null,
          },
        });

        results.push(permEntry);
      }

      // Purge any old overrides for targetDates so baseline takes immediate effect
      await prisma.gateDutyRoster.deleteMany({
        where: {
          gateId: data.gateId,
          date: { in: targetDates },
          isPermanent: false,
        },
      });

      await prisma.auditLog.create({
        data: {
          userId: req.user.id,
          action: 'PUBLISH_PERMANENT_ROSTER',
          details: `Published Permanent Master Roster for LC Gate ${gate.lcNumber} (${results.length} shifts, all 52 weeks) by ${req.user.role}`,
        },
      });

      const cleanPermGateLabel = gate.lcNumber.toUpperCase().startsWith('LC-') ? gate.lcNumber : `LC-${gate.lcNumber}`;
      const notificationsSummary = await notifyRosterPublishedPush({
        gateIds: [data.gateId],
        assignedUserIds: results.map(r => r.gatemanUserId),
        gateLabel: cleanPermGateLabel,
        periodLabel: 'Yearly Master Cycle',
        publisherId: req.user.id,
        publisherLabel: req.user.fullName || req.user.role || 'Supervisor',
        assignmentCount: results.length,
      });

      return res.json({
        success: true,
        mode: 'PERMANENT',
        message: `Permanent Master Duty Roster for LC Gate ${gate.lcNumber} published. This cycle will repeat automatically across all 52 weeks of the year.`,
        gateNumber: gate.lcNumber,
        assignedCount: results.length,
        notificationsSummary,
      });
    }

    // -------------------------------------------------------------
    // MODE: SPECIFIC_WEEK / MULTI-PERIOD (Overrides for specified dates)
    // -------------------------------------------------------------
    // Clear existing specific overrides for these targetDates to avoid duplicate or orphaned shift entries
    await prisma.gateDutyRoster.deleteMany({
      where: {
        gateId: data.gateId,
        date: { in: targetDates },
        isPermanent: false,
      },
    });

    const bulkSpecificRows: any[] = [];
    for (const item of data.assignments) {
      if (item.shiftCode === '-') continue;

      const targetUserId = item.gatemanId ?? item.gatemanUserId ?? 0;
      if (!targetUserId) continue;

      const resolvedShiftName = item.shiftName ||
        (item.shiftCode === '06-14' ? 'Morning Shift (06:00 - 14:00)' :
         item.shiftCode === '14-22' ? 'Evening Shift (14:00 - 22:00)' :
         item.shiftCode === '22-06' ? 'Night Shift (22:00 - 06:00)' :
         item.shiftCode === '08-20' ? 'Day Shift (08:00 - 20:00)' :
         item.shiftCode === '20-08' ? 'Night Shift (20:00 - 08:00)' :
         item.shiftCode === '07-19' ? 'Day Shift (07:00 - 19:00)' :
         item.shiftCode === '19-24' ? 'Evening Shift (19:00 - 24:00)' :
         item.shiftCode === '00-07' ? 'Night Shift (00:00 - 07:00)' :
         item.shiftCode === 'W/R' ? 'Weekly Rest (W/R)' :
         item.shiftCode === 'N/R' ? 'Night Rest (N/R)' : `Shift ${item.shiftCode}`);

      const resolvedTimes = resolveRosterTimesFallback(item.shiftCode, item.startTime, item.endTime);

      bulkSpecificRows.push({
        gateId: data.gateId,
        stationId,
        date: item.date || targetDates[0],
        shiftName: resolvedShiftName,
        startTime: resolvedTimes.startTime,
        endTime: resolvedTimes.endTime,
        gatemanUserId: targetUserId,
        createdById: req.user.id,
        weekStartDate: data.weekStartDate,
        dayOfWeek: item.dayOfWeek,
        shiftCode: item.shiftCode,
        isPermanent: false,
        isSplitShift: item.isSplitShift || false,
        secondaryStart: item.secondaryStart || null,
        secondaryEnd: item.secondaryEnd || null,
      });
    }

    if (bulkSpecificRows.length > 0) {
      await prisma.gateDutyRoster.createMany({
        data: bulkSpecificRows,
        skipDuplicates: true,
      });
    }

    await prisma.auditLog.create({
      data: {
        userId: req.user.id,
        action: 'PUBLISH_SPECIFIC_WEEK_ROSTER',
        details: `Published specific week overrides for LC Gate ${gate.lcNumber} (Week: ${data.weekStartDate}, ${bulkSpecificRows.length} assignments) by ${req.user.role}`,
      },
    });

    const cleanGateLabel = gate.lcNumber.toUpperCase().startsWith('LC-') ? gate.lcNumber : `LC-${gate.lcNumber}`;
    const notificationsSummary = await notifyRosterPublishedPush({
      gateIds: [data.gateId],
      assignedUserIds: bulkSpecificRows.map(r => r.gatemanUserId),
      gateLabel: cleanGateLabel,
      periodLabel: data.weekStartDate,
      publisherId: req.user.id,
      publisherLabel: req.user.fullName || req.user.role || 'Supervisor',
      assignmentCount: bulkSpecificRows.length,
    });

    return res.json({
      success: true,
      mode: 'SPECIFIC_WEEK',
      message: `Specific week duty roster for LC Gate ${gate.lcNumber} published. Other weeks remain on their standard cycle.`,
      gateNumber: gate.lcNumber,
      weekStartDate: data.weekStartDate,
      assignedCount: bulkSpecificRows.length,
      notificationsSummary,
    });
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/v1/roster/scan-chart
 * Multimodal OCR endpoint using Google Gemini Vision API to extract weekly duty roster charts
 * from camera photos or scanned documents prepared by PWI and countersigned by CPWI.
 */
router.post('/scan-chart', upload.single('image'), async (req: any, res, next) => {
  try {
    if (!isRosterAuthor(req.user)) {
      return res.status(403).json({
        error: 'Forbidden: Roster charts can only be prepared by PWI primarily or CPWI.',
      });
    }

    if (!req.file || !req.file.buffer) {
      return res.status(400).json({
        error: 'No image file uploaded. Please provide a clear photo of the roster chart in the "image" field.',
      });
    }

    const hintGateId = req.body.gateId ? parseInt(req.body.gateId, 10) : undefined;
    const hintStationId = req.body.stationId ? parseInt(req.body.stationId, 10) : undefined;
    const weekStartDate = req.body.weekStartDate as string | undefined;
    const periodType = (req.body.periodType as any) || 'AUTO';
    const shiftRegime = (req.body.shiftRegime as any) || 'AUTO';

    const result = await analyzeRosterChartWithGemini(
      req.file.buffer,
      req.file.mimetype || 'image/jpeg',
      {
        division: req.user.division,
        hintGateId,
        hintStationId,
        weekStartDate,
        periodType,
        shiftRegime,
      }
    );

    return res.json({
      success: true,
      data: result,
    });
  } catch (error: any) {
    console.error('[RosterScan] Error processing chart:', error);
    return res.status(500).json({
      error: error.message || 'Failed to process duty roster chart image. Please ensure the chart photo is clear.',
    });
  }
});

/**
 * GET /api/v1/roster/staff-search?gateId=...&q=...
 * Searches approved Gatemen & Restkeepers in the same division/station to add to a gate roster.
 */
router.get('/staff-search', async (req: any, res, next) => {
  try {
    if (!isRosterAuthor(req.user)) {
      return res.status(403).json({ error: 'Forbidden' });
    }

    const gateId = req.query.gateId ? parseInt(String(req.query.gateId), 10) : null;
    const q = String(req.query.q || '').trim();

    let divisionFilter: string | undefined;
    let zoneFilter: string | undefined;
    if (gateId && !isNaN(gateId)) {
      if (!(await ensureGateAccess(req, res, gateId))) return;
      const gate = await prisma.lCGate.findUnique({
        where: { id: gateId },
        include: { station: { select: { division: true, zone: true } } },
      });
      divisionFilter = gate?.division || gate?.station?.division || undefined;
      zoneFilter = gate?.zone || gate?.station?.zone || undefined;
    } else if (!isDeveloperUser(req.user)) {
      const caller = await prisma.user.findUnique({
        where: { id: req.user.id },
        select: { division: true, zone: true, station: { select: { division: true, zone: true } } },
      });
      const callerDiv = caller?.division || caller?.station?.division || req.user.division;
      const callerZone = caller?.zone || caller?.station?.zone || req.user.zone;
      if (callerDiv && callerDiv !== 'All Divisions') {
        divisionFilter = callerDiv;
      } else if (callerZone) {
        zoneFilter = callerZone;
      } else {
        return res.json({ staff: [] });
      }
    }

    const users = await prisma.user.findMany({
      where: {
        status: 'APPROVED',
        ...(divisionFilter ? {
          OR: [
            { division: { equals: divisionFilter, mode: 'insensitive' } },
            { station: { division: { equals: divisionFilter, mode: 'insensitive' } } },
          ],
        } : zoneFilter ? {
          OR: [
            { zone: { equals: zoneFilter, mode: 'insensitive' } },
            { station: { zone: { equals: zoneFilter, mode: 'insensitive' } } },
          ],
        } : {}),
        AND: [
          {
            OR: [
              { role: { name: { in: ['Gateman', 'Restkeeper'] } } },
              { designation: { contains: 'Gateman', mode: 'insensitive' } },
              { designation: { contains: 'Restkeeper', mode: 'insensitive' } },
            ],
          },
          ...(q ? [{
            OR: [
              { fullName: { contains: q, mode: 'insensitive' as const } },
              { employeeId: { contains: q, mode: 'insensitive' as const } },
              { mobile: { contains: q } },
            ],
          }] : []),
        ],
      },
      select: {
        id: true,
        fullName: true,
        employeeId: true,
        mobile: true,
        designation: true,
        station: { select: { id: true, name: true, code: true } },
        assignedGates: {
          include: { gate: { select: { id: true, lcNumber: true } } },
        },
      },
      orderBy: { fullName: 'asc' },
      take: 40,
    });

    return res.json({ staff: users });
  } catch (error) {
    next(error);
  }
});

const addGatemanSchema = z.object({
  gateId: z.coerce.number().int().positive(),
  existingUserId: z.coerce.number().int().positive().optional(),
  fullName: z.string().trim().min(2).optional(),
  mobile: z.string().trim().optional(),
  email: z.string().trim().optional(),
  employeeId: z.string().trim().optional(),
});

/**
 * POST /api/v1/roster/add-gateman
 * Links an existing Gateman/Restkeeper to the LC Gate OR creates a pre-registered Gateman account
 * so they immediately appear in Gate Roster, Staff Attendance, and My Shifts.
 */
router.post('/add-gateman', async (req: any, res, next) => {
  try {
    if (!isRosterAuthor(req.user)) {
      return res.status(403).json({ error: 'Forbidden' });
    }

    const data = addGatemanSchema.parse(req.body);
    const gate = await prisma.lCGate.findUnique({
      where: { id: data.gateId },
      include: { station: true },
    });
    if (!gate) {
      return res.status(404).json({ error: 'LC Gate not found' });
    }
    if (!(await ensureGateAccess(req, res, data.gateId))) return;

    const gateDiv = (gate.division || gate.station?.division || '').trim().toLowerCase();
    const isSameDivisionScope = (target: { division?: string | null }) => {
      if (isDeveloperUser(req.user)) return true;
      const targetDiv = (target.division || '').trim().toLowerCase();
      if (gateDiv && targetDiv && gateDiv !== targetDiv) return false;
      return true;
    };

    let targetUserId: number;
    let resolvedUser: any;

    if (data.existingUserId) {
      const existing = await prisma.user.findUnique({ where: { id: data.existingUserId } });
      if (!existing) {
        return res.status(404).json({ error: 'Selected staff member not found' });
      }
      if (!isSameDivisionScope(existing)) {
        return res.status(403).json({ error: 'Forbidden: Selected staff member belongs to a different division.' });
      }
      targetUserId = existing.id;
      resolvedUser = existing;
    } else {
      if (!data.fullName) {
        return res.status(400).json({ error: 'Full Name is required' });
      }
      const rawDigits = (data.mobile || '').replace(/\D/g, '');
      const cleanMobile = rawDigits.length >= 10 ? rawDigits.slice(-10) : '';
      const cleanEmail = (data.email || '').trim().toLowerCase();
      const emailValid = /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(cleanEmail);
      const cleanEmpId = (data.employeeId || '').trim();

      if (rawDigits.length > 0 && cleanMobile.length !== 10) {
        return res.status(400).json({ error: 'Mobile Number must be 10 digits' });
      }
      if (cleanEmail.length > 0 && !emailValid) {
        return res.status(400).json({ error: 'Enter a valid Email Address' });
      }
      if (cleanMobile.length !== 10 && !emailValid) {
        return res.status(400).json({ error: 'Provide at least a valid 10-digit Mobile Number or an Email Address' });
      }

      // Check if already registered by mobile, email, or employeeId
      const existingMatch = await prisma.user.findFirst({
        where: {
          OR: [
            ...(cleanMobile ? [{ mobile: cleanMobile }] : []),
            ...(emailValid ? [{ email: { equals: cleanEmail, mode: 'insensitive' as const } }] : []),
            ...(cleanEmpId ? [{ employeeId: { equals: cleanEmpId, mode: 'insensitive' as const } }] : []),
          ],
        },
      });

      if (existingMatch) {
        if (!isSameDivisionScope(existingMatch)) {
          return res.status(403).json({ error: 'Forbidden: Matched staff member belongs to a different division.' });
        }
        targetUserId = existingMatch.id;
        resolvedUser = existingMatch;
      } else {
        const gatemanRole = await prisma.role.findFirst({
          where: { name: { equals: 'Gateman', mode: 'insensitive' } },
        });
        const uniqueSuffix = `${Date.now()}`.slice(-6);
        const randTwo = Math.floor(10 + Math.random() * 90);
        const finalMobile = cleanMobile || `00${uniqueSuffix}${randTwo}`;
        const finalEmpId = cleanEmpId || (cleanMobile ? `GM_${cleanMobile}` : `GM_${uniqueSuffix}${randTwo}`);
        const finalEmail = emailValid
          ? cleanEmail
          : `${finalEmpId.toLowerCase().replace(/[^a-z0-9_.-]/g, '_')}@lcplatform.local`;
        const initialPassword = crypto.randomBytes(32).toString('hex');
        const passwordHash = await bcrypt.hash(initialPassword, 10);

        const created = await prisma.user.create({
          data: {
            fullName: data.fullName,
            mobile: finalMobile,
            email: finalEmail,
            employeeId: finalEmpId,
            department: 'Engineering',
            designation: 'Gateman',
            roleId: gatemanRole?.id ?? null,
            status: 'APPROVED',
            mustChangePassword: true,
            passwordHash,
            zone: gate.zone || gate.station?.zone || req.user.zone || null,
            division: gate.division || gate.station?.division || req.user.division || null,
            stationId: gate.stationId || null,
          },
        });
        targetUserId = created.id;
        resolvedUser = created;
      }
    }

    // Link user to this LC Gate if not already linked
    const existingLink = await prisma.userGate.findFirst({
      where: { userId: targetUserId, gateId: data.gateId },
    });
    if (!existingLink) {
      await prisma.userGate.create({
        data: { userId: targetUserId, gateId: data.gateId },
      });
    }

    await prisma.auditLog.create({
      data: {
        userId: req.user.id,
        action: 'ROSTER_ADD_GATEMAN',
        details: `Added ${resolvedUser.fullName} (${resolvedUser.employeeId}) to LC Gate ${gate.lcNumber} roster by ${req.user.role}`,
      },
    });

    return res.json({
      success: true,
      user: {
        id: resolvedUser.id,
        fullName: resolvedUser.fullName,
        employeeId: resolvedUser.employeeId,
        mobile: resolvedUser.mobile,
      },
    });
  } catch (error) {
    next(error);
  }
});

export default router;
