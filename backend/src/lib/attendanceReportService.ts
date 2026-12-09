import { prisma } from './prisma';
import { formatISTDateDisplay, getISTDateString } from './timeUtils';

export interface AttendanceReportFilter {
  startDate?: string; // YYYY-MM-DD
  endDate?: string; // YYYY-MM-DD
  stationId?: number;
  gateId?: number;
  gateIds?: number[];
  userId?: number;
  designation?: string;
  search?: string;
  statusFilter?: string; // 'ALL' | 'PRESENT' | 'LATE' | 'COMPLETED' | 'ON_DUTY'
  severity?: string;
  type?: string;
  shiftCode?: string;
  status?: string;
  page?: number;
  limit?: number;
}

export interface AttendanceSessionRecord {
  id: string;
  date: string;
  dateFormatted: string;
  user: {
    id: number;
    fullName: string;
    employeeId: string;
    designation: string;
    mobile: string;
    isRestkeeper: boolean;
  };
  gate: {
    id: number;
    lcNumber: string;
    locationName: string;
    stationName: string;
    division: string;
    zone: string;
  };
  shift: {
    name: string;
    code: string;
    scheduledStart: string;
    scheduledEnd: string;
    isSplitShift: boolean;
  };
  relieverDescription?: string | null;
  checkIn: {
    timestamp: Date | null;
    timeFormatted: string;
    status: string;
    minutesLate: number;
    faceConfidence: number | null;
    geofenceDistanceMeters: number | null;
    isGeofenceVerified: boolean;
    selfieUrl: string | null;
  } | null;
  checkOut: {
    timestamp: Date | null;
    timeFormatted: string;
    status: string;
    faceConfidence: number | null;
    geofenceDistanceMeters: number | null;
    selfieUrl: string | null;
  } | null;
  totalDurationMinutes: number | null;
  totalDurationFormatted: string;
  dutyStatus: 'COMPLETED' | 'ON_DUTY' | 'LATE' | 'MISSED' | 'CHECK_OUT_ONLY';
}

export interface AttendanceReportResult {
  startDateStr: string;
  endDateStr: string;
  metrics: {
    totalSessions: number;
    completedSessions: number;
    currentlyOnDuty: number;
    lateSessions: number;
    onTimePercentage: number;
    totalDutyHoursFormatted: string;
    reportingGatesCount: number;
    reportingStaffCount: number;
  };
  records: AttendanceSessionRecord[];
}

export interface AttendanceExceptionRecord {
  id: string;
  date: string;
  dateFormatted: string;
  exceptionType:
    | 'EXTENDED_DUTY'
    | 'UNMANNED_GATE'
    | 'OFFLINE_SYNC_REJECTED'
    | 'SUPERVISOR_FORCE_CHECKOUT';
  severity: 'LOW' | 'MODERATE' | 'CRITICAL';
  severityLabel: string;
  user: {
    id: number;
    fullName: string;
    employeeId: string;
    designation: string;
    mobile: string;
  } | null;
  gate: {
    id: number;
    lcNumber: string;
    locationName: string;
    stationName: string;
    division: string;
  };
  shift: {
    name: string;
    code: string;
    scheduledStart: string;
    scheduledEnd: string;
  };
  delayMinutes: number;
  delayFormatted: string;
  actualPunchTime: string | null;
  description: string;
  correctiveAction: string;
}

export interface AttendanceExceptionReportResult {
  startDateStr: string;
  endDateStr: string;
  metrics: {
    totalExceptions: number;
    lateArrivalsCount: number;
    extendedDutyCount: number;
    unstaffedGateCount: number;
    earlyDeparturesCount: number;
    geofenceBreachCount: number;
    offlineRejectedCount: number;
    supervisorForceCheckoutCount: number;
    totalDelayMinutes: number;
    totalDelayHoursFormatted: string;
    safetyComplianceScore: number;
  };
  exceptions: AttendanceExceptionRecord[];
}

/**
 * Format minutes into readable human duration: e.g. "12h 15m" or "45m"
 */
function formatMinutesHuman(minutes: number): string {
  if (minutes <= 0) return '0m';
  const h = Math.floor(minutes / 60);
  const m = minutes % 60;
  if (h === 0) return `${m}m`;
  if (m === 0) return `${h}h`;
  return `${h}h ${m}m`;
}

/**
 * Scope enforcement helper for Indian Railways hierarchy
 */
export function buildHierarchyWhereClause(
  requestingUser: any,
  baseWhere: any = {},
  hasScopedGateFilter = false
) {
  const roleName = typeof requestingUser?.role === 'string'
    ? requestingUser.role
    : (requestingUser?.role?.name || '');
  const role = roleName.toLowerCase();
  const desig = (requestingUser?.designation || '').toLowerCase();

  // 1. Gateman / Restkeeper: Self Only
  if (role === 'gateman' || role === 'restkeeper' || desig.includes('gateman') || desig.includes('restkeeper')) {
    baseWhere.userId = requestingUser.id;
    return baseWhere;
  }

  // 2. Station Master & PWI / CPWI / SSE (P.WAY):
  // reports.ts already resolves exact assigned gates (including multi-station CPWI/SM).
  // Only fall back to single home stationId if caller did not supply scoped gateIds.
  if (
    role.includes('station master') || desig.includes('station master') || role === 'sm' ||
    role.includes('pwi') || desig.includes('pwi') || desig.includes('sse/p.way') || desig.includes('je/p.way')
  ) {
    if (!hasScopedGateFilter && requestingUser.stationId) {
      baseWhere.stationId = requestingUser.stationId;
    }
    return baseWhere;
  }

  // 3. Divisional Officers (Sr. DOM, DOM, ADOM, Sr. DEN, DEN, ADEN):
  const userDivision = requestingUser.division;
  if (userDivision && userDivision.toLowerCase() !== 'all divisions' && userDivision.toLowerCase() !== 'all') {
    baseWhere.station = { division: { equals: userDivision, mode: 'insensitive' } };
    return baseWhere;
  }

  // 4. Zonal Officers (GM, PCE):
  const userZone = requestingUser.zone;
  if (userZone && userZone.toLowerCase() !== 'all zones' && userZone.toLowerCase() !== 'all') {
    baseWhere.station = { zone: { equals: userZone, mode: 'insensitive' } };
    return baseWhere;
  }

  return baseWhere;
}

/**
 * Fetches the Master Shift Attendance Report: pairs check-in & check-out logs into duty sessions
 */
export async function getAttendanceReportData(
  filter: AttendanceReportFilter,
  requestingUser: any
): Promise<AttendanceReportResult> {
  const startDateStr = filter.startDate || getISTDateString(new Date());
  const endDateStr = filter.endDate || startDateStr;

  // Build query where clause (roster-free)
  const where: any = {
    date: {
      gte: startDateStr,
      lte: endDateStr,
    },
    status: { not: 'REJECTED' },
  };

  const hasScopedGateFilter = Boolean((filter.gateIds && filter.gateIds.length > 0) || filter.gateId);
  buildHierarchyWhereClause(requestingUser, where, hasScopedGateFilter);

  if (filter.stationId) where.stationId = filter.stationId;
  if (filter.gateIds && filter.gateIds.length > 0) {
    where.gateId = { in: filter.gateIds };
  } else if (filter.gateId) {
    where.gateId = filter.gateId;
  }
  if (filter.userId) where.userId = filter.userId;

  // Fetch all valid attendance punches in chronological order (no GateDutyRoster join)
  const punches = await prisma.shiftAttendance.findMany({
    where,
    include: {
      user: {
        select: {
          id: true,
          fullName: true,
          employeeId: true,
          designation: true,
          mobile: true,
          role: { select: { name: true } },
        },
      },
      station: { select: { id: true, name: true, code: true, division: true, zone: true } },
      gate: {
        include: {
          station: { select: { id: true, name: true, code: true, division: true, zone: true } },
        },
      },
    },
    orderBy: [{ timestamp: 'asc' }, { id: 'asc' }],
  });

  // Pair punches chronologically per userId so multiple same-day check-in/out cycles remain distinct rows
  const openCheckInByUser = new Map<number, any>();
  const pairedSessions: Array<{ key: string; checkIn: any; checkOut: any }> = [];

  for (const punch of punches) {
    const uid = punch.userId;
    if (punch.type === 'CHECK_IN') {
      const existingOpen = openCheckInByUser.get(uid);
      if (existingOpen) {
        pairedSessions.push({
          key: `in_${existingOpen.id}`,
          checkIn: existingOpen,
          checkOut: null,
        });
      }
      openCheckInByUser.set(uid, punch);
    } else if (punch.type === 'CHECK_OUT') {
      const openCheckIn = openCheckInByUser.get(uid);
      if (openCheckIn) {
        pairedSessions.push({
          key: `pair_${openCheckIn.id}_${punch.id}`,
          checkIn: openCheckIn,
          checkOut: punch,
        });
        openCheckInByUser.delete(uid);
      } else {
        pairedSessions.push({
          key: `out_${punch.id}`,
          checkIn: null,
          checkOut: punch,
        });
      }
    }
  }

  for (const openCheckIn of openCheckInByUser.values()) {
    pairedSessions.push({
      key: `in_${openCheckIn.id}`,
      checkIn: openCheckIn,
      checkOut: null,
    });
  }

  // Sort most recent first for register display
  pairedSessions.sort((a, b) => {
    const tA = (a.checkIn || a.checkOut).timestamp.getTime();
    const tB = (b.checkIn || b.checkOut).timestamp.getTime();
    return tB - tA;
  });

  const records: AttendanceSessionRecord[] = [];
  let totalDutyMinutes = 0;
  let completedCount = 0;
  let onDutyCount = 0;

  const reportingGateIds = new Set<number>();
  const reportingUserIds = new Set<number>();

  for (const session of pairedSessions) {
    const primary = session.checkIn || session.checkOut;
    if (!primary) continue;

    if (primary.gateId) {
      reportingGateIds.add(primary.gateId);
    }
    if (primary.userId) {
      reportingUserIds.add(primary.userId);
    }

    const checkIn = session.checkIn;
    const checkOut = session.checkOut;

    let durationMins: number | null = null;
    let dutyStatus: AttendanceSessionRecord['dutyStatus'] = 'ON_DUTY';

    if (checkIn && checkOut) {
      const diffMs = checkOut.timestamp.getTime() - checkIn.timestamp.getTime();
      durationMins = Math.max(0, Math.round(diffMs / (1000 * 60)));
      totalDutyMinutes += durationMins;
      dutyStatus = 'COMPLETED';
      completedCount++;
    } else if (checkIn && !checkOut) {
      dutyStatus = 'ON_DUTY';
      onDutyCount++;
    } else if (!checkIn && checkOut) {
      dutyStatus = 'CHECK_OUT_ONLY';
    }

    const isRestkeeper =
      primary.user?.role?.name === 'Restkeeper' ||
      (primary.user?.designation || '').toLowerCase().includes('restkeeper');

    const checkInTimeStr = checkIn
      ? checkIn.timestamp.toLocaleTimeString('en-IN', { timeZone: 'Asia/Kolkata', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: true })
      : '-';

    const checkOutTimeStr = checkOut
      ? checkOut.timestamp.toLocaleTimeString('en-IN', { timeZone: 'Asia/Kolkata', hour: '2-digit', minute: '2-digit', second: '2-digit', hour12: true })
      : (dutyStatus === 'ON_DUTY' ? 'Still On Duty' : '-');

    const openElapsedMins = (checkIn && !checkOut)
      ? Math.max(0, Math.round((Date.now() - checkIn.timestamp.getTime()) / 60000))
      : null;

    records.push({
      id: session.key,
      date: primary.date,
      dateFormatted: formatISTDateDisplay(primary.date),
      user: {
        id: primary.user?.id || primary.userId || 0,
        fullName: primary.user?.fullName || 'Staff Member',
        employeeId: primary.user?.employeeId || 'N/A',
        designation: primary.user?.designation || 'Gateman',
        mobile: primary.user?.mobile || '-',
        isRestkeeper,
      },
      gate: {
        id: primary.gate?.id || primary.gateId || 0,
        lcNumber: primary.gate?.lcNumber || (primary.gateId ? `Gate #${primary.gateId}` : 'Station General'),
        locationName: primary.gate?.locationName || primary.gate?.name || primary.station?.name || 'LC Gate',
        stationName: primary.gate?.station?.name || primary.station?.name || 'N/A',
        division: primary.gate?.station?.division || primary.station?.division || 'Central Railway',
        zone: primary.gate?.station?.zone || primary.station?.zone || 'Central Railway',
      },
      shift: {
        name: 'Gate Duty',
        code: 'GATE',
        scheduledStart: '-',
        scheduledEnd: '-',
        isSplitShift: false,
      },
      relieverDescription: checkOut?.relieverDescription ?? null,
      checkIn: checkIn ? {
        timestamp: checkIn.timestamp,
        timeFormatted: checkInTimeStr,
        status: checkIn.status,
        minutesLate: 0,
        faceConfidence: (checkIn as any).similarityScore ?? null,
        geofenceDistanceMeters: (checkIn as any).distanceMeters ?? null,
        isGeofenceVerified: Boolean((checkIn as any).geofencePassed),
        selfieUrl: checkIn.selfieUrl,
      } : null,
      checkOut: checkOut ? {
        timestamp: checkOut.timestamp,
        timeFormatted: checkOutTimeStr,
        status: checkOut.status,
        faceConfidence: (checkOut as any).similarityScore ?? null,
        geofenceDistanceMeters: (checkOut as any).distanceMeters ?? null,
        selfieUrl: checkOut.selfieUrl,
      } : null,
      totalDurationMinutes: durationMins ?? openElapsedMins,
      totalDurationFormatted: durationMins !== null
        ? formatMinutesHuman(durationMins)
        : (openElapsedMins !== null ? `On Duty (${formatMinutesHuman(openElapsedMins)})` : 'In Progress'),
      dutyStatus,
    });
  }

  let filteredRecords = records;
  if (filter.search && filter.search.trim().length > 0) {
    const q = filter.search.trim().toLowerCase();
    filteredRecords = records.filter(r =>
      r.user.fullName.toLowerCase().includes(q) ||
      r.user.employeeId.toLowerCase().includes(q) ||
      r.gate.lcNumber.toLowerCase().includes(q) ||
      r.gate.locationName.toLowerCase().includes(q)
    );
  }

  const requestedStatus = (filter.statusFilter || filter.status || 'ALL').trim().toUpperCase();
  const VALID_DUTY_STATUSES = new Set(['COMPLETED', 'ON_DUTY', 'CHECK_OUT_ONLY']);
  if (requestedStatus !== 'ALL' && VALID_DUTY_STATUSES.has(requestedStatus)) {
    filteredRecords = filteredRecords.filter(r => r.dutyStatus === requestedStatus);
  }

  const totalSessions = records.length;

  return {
    startDateStr,
    endDateStr,
    metrics: {
      totalSessions,
      completedSessions: completedCount,
      currentlyOnDuty: onDutyCount,
      lateSessions: 0,
      onTimePercentage: 100,
      totalDutyHoursFormatted: formatMinutesHuman(totalDutyMinutes),
      reportingGatesCount: reportingGateIds.size,
      reportingStaffCount: reportingUserIds.size,
    },
    records: filteredRecords,
  };
}

/**
 * Fetches Roster-Free & Manual-Fallback-Free Attendance Exception Audit Report:
 * 1. EXTENDED_DUTY (> 12 hours / 720 mins)
 * 2. UNMANNED_GATE (active gate currently having 0 gatemen ON_DUTY)
 * 3. OFFLINE_SYNC_REJECTED (failed offline biometric/geofence/mockGPS/reliever verifications)
 * 4. SUPERVISOR_FORCE_CHECKOUT (emergency duty close by supervisor)
 */
export async function getAttendanceExceptionReportData(
  filter: AttendanceReportFilter,
  requestingUser: any
): Promise<AttendanceExceptionReportResult> {
  const masterData = await getAttendanceReportData(filter, requestingUser);
  const exceptions: AttendanceExceptionRecord[] = [];

  let extendedDutyCount = 0;
  let unstaffedGateCount = 0;
  let geofenceBreachCount = 0;
  let offlineRejectedCount = 0;
  let supervisorForceCheckoutCount = 0;
  let totalExcessMinutes = 0;

  // 1. Identify EXTENDED_DUTY (> 12 hours = 720 minutes)
  for (const session of masterData.records) {
    const mins = session.totalDurationMinutes ?? 0;
    if (session.checkIn && mins > 720) {
      const excess = mins - 720;
      totalExcessMinutes += excess;
      extendedDutyCount++;

      const severity: AttendanceExceptionRecord['severity'] = mins > 960 ? 'CRITICAL' : 'MODERATE';
      const statusSuffix = session.dutyStatus === 'ON_DUTY' ? ' (Still ON_DUTY)' : '';

      exceptions.push({
        id: `ext_${session.id}`,
        date: session.date,
        dateFormatted: session.dateFormatted,
        exceptionType: 'EXTENDED_DUTY',
        severity,
        severityLabel: 'Extended Duty (>12h)',
        user: session.user,
        gate: session.gate,
        shift: session.shift,
        delayMinutes: excess,
        delayFormatted: `${formatMinutesHuman(mins)} total (+${formatMinutesHuman(excess)})`,
        actualPunchTime: session.checkIn.timeFormatted,
        description: `${session.user.fullName} worked ${formatMinutesHuman(mins)}${statusSuffix} at ${session.gate.lcNumber}, exceeding the 12-hour single-duty threshold.`,
        correctiveAction: session.dutyStatus === 'ON_DUTY'
          ? 'Verify reliever handover or use Supervisor Emergency End Duty if phone failed.'
          : 'Review shift handover & overtime compliance.',
      });
    }
  }

  // 2. Identify Currently Unmanned Gates (active gates with 0 gatemen ON_DUTY)
  const gateWhere: any = {};
  const hasScopedGateFilter = Boolean((filter.gateIds && filter.gateIds.length > 0) || filter.gateId);
  if (filter.gateIds && filter.gateIds.length > 0) {
    gateWhere.id = { in: filter.gateIds };
  } else if (filter.gateId) {
    gateWhere.id = filter.gateId;
  } else if (filter.stationId) {
    gateWhere.stationId = filter.stationId;
  } else if (!hasScopedGateFilter && requestingUser) {
    const tempWhere: any = {};
    buildHierarchyWhereClause(requestingUser, tempWhere, false);
    if (tempWhere.stationId) gateWhere.stationId = tempWhere.stationId;
    if (tempWhere.station) gateWhere.station = tempWhere.station;
    if (tempWhere.userId) {
      gateWhere.userGates = { some: { userId: tempWhere.userId } };
    }
  }

  const scopedGates = await prisma.lCGate.findMany({
    where: gateWhere,
    include: {
      station: { select: { id: true, name: true, division: true } },
    },
    orderBy: { lcNumber: 'asc' },
  });

  const todayStr = getISTDateString(new Date());
  const todayFormatted = formatISTDateDisplay(todayStr);

  if (scopedGates.length > 0) {
    const scopedGateIds = scopedGates.map((g) => g.id);
    const recentGatePunches = await prisma.shiftAttendance.findMany({
      where: {
        gateId: { in: scopedGateIds },
        status: { not: 'REJECTED' },
      },
      distinct: ['userId'],
      orderBy: [{ timestamp: 'desc' }, { id: 'desc' }],
      select: { userId: true, gateId: true, type: true },
    });

    const onDutyGateIds = new Set(
      recentGatePunches
        .filter((p) => p.type === 'CHECK_IN' && p.gateId)
        .map((p) => p.gateId!)
    );

    for (const gate of scopedGates) {
      if (!onDutyGateIds.has(gate.id)) {
        unstaffedGateCount++;
        exceptions.push({
          id: `unmanned_${gate.id}`,
          date: todayStr,
          dateFormatted: todayFormatted,
          exceptionType: 'UNMANNED_GATE',
          severity: 'CRITICAL',
          severityLabel: 'CRITICAL: Gate Unmanned',
          user: null,
          gate: {
            id: gate.id,
            lcNumber: gate.lcNumber,
            locationName: gate.locationName || gate.name || 'LC Gate',
            stationName: gate.station?.name || 'N/A',
            division: gate.station?.division || 'Central Railway',
          },
          shift: {
            name: 'Live Gate Status',
            code: 'LIVE',
            scheduledStart: '-',
            scheduledEnd: '-',
          },
          delayMinutes: 0,
          delayFormatted: '0 On Duty',
          actualPunchTime: null,
          description: `No gateman is currently checked in (ON_DUTY) at ${gate.lcNumber} (${gate.locationName || 'LC Gate'}).`,
          correctiveAction: 'Verify gate staffing immediately and confirm gateman Check-In.',
        });
      }
    }
  }

  // 3. Query AttendanceExceptionLog for OFFLINE_SYNC_REJECTED and SUPERVISOR_FORCE_CHECKOUT
  const startUtc = new Date(`${masterData.startDateStr}T00:00:00+05:30`);
  const endUtc = new Date(`${masterData.endDateStr}T23:59:59+05:30`);
  const logWhere: any = {
    createdAt: { gte: startUtc, lte: endUtc },
  };
  if (filter.gateIds && filter.gateIds.length > 0) {
    logWhere.gateId = { in: filter.gateIds };
  } else if (filter.gateId) {
    logWhere.gateId = filter.gateId;
  } else if (filter.stationId) {
    logWhere.stationId = filter.stationId;
  } else {
    buildHierarchyWhereClause(requestingUser, logWhere, false);
  }
  if (filter.userId) logWhere.userId = filter.userId;

  const auditLogs = await prisma.attendanceExceptionLog.findMany({
    where: logWhere,
    include: {
      user: { select: { id: true, fullName: true, employeeId: true, designation: true, mobile: true } },
      gate: { include: { station: { select: { name: true, division: true } } } },
      station: { select: { name: true, division: true } },
    },
    orderBy: { createdAt: 'desc' },
  });

  for (const log of auditLogs) {
    const logDateStr = getISTDateString(log.createdAt);
    const punchTimeFormatted = (log.clientRecordedAt || log.createdAt).toLocaleTimeString('en-IN', {
      timeZone: 'Asia/Kolkata',
      hour: '2-digit',
      minute: '2-digit',
      hour12: true,
    });

    if (log.exceptionType === 'OFFLINE_SYNC_REJECTED') {
      offlineRejectedCount++;
      if (log.reasonCode === 'GEOFENCE_BREACH' || log.reasonCode === 'MOCK_GPS_DETECTED') {
        geofenceBreachCount++;
      }
      const isCriticalReason = log.reasonCode === 'PROXY_FACE_DETECTED' || log.reasonCode === 'MOCK_GPS_DETECTED';
      exceptions.push({
        id: `off_rej_${log.id}`,
        date: logDateStr,
        dateFormatted: formatISTDateDisplay(logDateStr),
        exceptionType: 'OFFLINE_SYNC_REJECTED',
        severity: isCriticalReason ? 'CRITICAL' : 'MODERATE',
        severityLabel: `Offline Rejected (${log.reasonCode})`,
        user: log.user
          ? {
              id: log.user.id,
              fullName: log.user.fullName,
              employeeId: log.user.employeeId,
              designation: log.user.designation || 'Gateman',
              mobile: log.user.mobile || '-',
            }
          : null,
        gate: {
          id: log.gate?.id || log.gateId || 0,
          lcNumber: log.gate?.lcNumber || (log.gateId ? `Gate #${log.gateId}` : 'N/A'),
          locationName: log.gate?.locationName || 'LC Gate',
          stationName: log.gate?.station?.name || log.station?.name || 'N/A',
          division: log.gate?.station?.division || log.station?.division || 'Central Railway',
        },
        shift: {
          name: log.punchType ? `Offline ${log.punchType}` : 'Offline Punch',
          code: 'OFFLINE',
          scheduledStart: '-',
          scheduledEnd: '-',
        },
        delayMinutes: 0,
        delayFormatted: log.distanceMeters != null ? `${Math.round(log.distanceMeters)}m` : log.reasonCode,
        actualPunchTime: punchTimeFormatted,
        description: log.description,
        correctiveAction: 'Follow up with gateman to mark valid biometric attendance at the gate.',
      });
    } else if (log.exceptionType === 'SUPERVISOR_FORCE_CHECKOUT') {
      supervisorForceCheckoutCount++;
      exceptions.push({
        id: `force_${log.id}`,
        date: logDateStr,
        dateFormatted: formatISTDateDisplay(logDateStr),
        exceptionType: 'SUPERVISOR_FORCE_CHECKOUT',
        severity: 'MODERATE',
        severityLabel: 'Supervisor Emergency End Duty',
        user: log.user
          ? {
              id: log.user.id,
              fullName: log.user.fullName,
              employeeId: log.user.employeeId,
              designation: log.user.designation || 'Gateman',
              mobile: log.user.mobile || '-',
            }
          : null,
        gate: {
          id: log.gate?.id || log.gateId || 0,
          lcNumber: log.gate?.lcNumber || (log.gateId ? `Gate #${log.gateId}` : 'N/A'),
          locationName: log.gate?.locationName || 'LC Gate',
          stationName: log.gate?.station?.name || log.station?.name || 'N/A',
          division: log.gate?.station?.division || log.station?.division || 'Central Railway',
        },
        shift: {
          name: 'Emergency Release',
          code: 'FORCE_OUT',
          scheduledStart: '-',
          scheduledEnd: '-',
        },
        delayMinutes: 0,
        delayFormatted: 'Supervisor Closed',
        actualPunchTime: punchTimeFormatted,
        description: log.description,
        correctiveAction: 'Verify device/handover status with concerned gateman.',
      });
    }
  }

  let filteredExceptions = exceptions;
  if (filter.severity && filter.severity.trim().toUpperCase() !== 'ALL') {
    const sevTarget = filter.severity.trim().toUpperCase();
    filteredExceptions = filteredExceptions.filter((e) => e.severity === sevTarget);
  }
  if (filter.type && filter.type.trim().toUpperCase() !== 'ALL') {
    const typeTarget = filter.type.trim().toUpperCase();
    filteredExceptions = filteredExceptions.filter((e) => e.exceptionType === typeTarget);
  }

  filteredExceptions.sort((a, b) => {
    const sevWeight = { CRITICAL: 3, MODERATE: 2, LOW: 1 };
    if (sevWeight[b.severity] !== sevWeight[a.severity]) {
      return sevWeight[b.severity] - sevWeight[a.severity];
    }
    return b.date.localeCompare(a.date);
  });

  const totalExceptions = filteredExceptions.length;
  const totalBase = Math.max(scopedGates.length, masterData.metrics.totalSessions, 1);
  const complianceScore = Math.max(
    0,
    Math.round(((totalBase - unstaffedGateCount - extendedDutyCount * 0.5 - offlineRejectedCount * 0.5) / totalBase) * 1000) / 10
  );

  return {
    startDateStr: masterData.startDateStr,
    endDateStr: masterData.endDateStr,
    metrics: {
      totalExceptions,
      lateArrivalsCount: extendedDutyCount,
      extendedDutyCount,
      unstaffedGateCount,
      earlyDeparturesCount: supervisorForceCheckoutCount,
      geofenceBreachCount,
      offlineRejectedCount,
      supervisorForceCheckoutCount,
      totalDelayMinutes: totalExcessMinutes,
      totalDelayHoursFormatted: formatMinutesHuman(totalExcessMinutes),
      safetyComplianceScore: complianceScore,
    },
    exceptions: filteredExceptions,
  };
}

