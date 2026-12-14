import { Router, Response } from 'express';
import { z } from 'zod';
import ExcelJS from 'exceljs';
import PDFDocument from 'pdfkit';
import path from 'path';
import fs from 'fs';
import { prisma } from '../lib/prisma';
import { authenticate, AuthRequest, ensureGateAccess, isDeveloperUser, requireAdmin, requireModule } from '../middleware/auth';
import { buildUserGateWhereClause } from '../lib/railwayHierarchy';
import {
  formatISTTimeString,
  getISTDateRangeDefaults,
  getISTDateString,
  getISTHour,
  getISTUtcDateBounds,
} from '../lib/timeUtils';
import { syncHistoricalTelemetryEvents } from '../lib/telemetryMonitor';
import { getDirectoryRevisionToken } from '../lib/revisionManager';
import {
  bumpReportRevisionInTx,
  recordEventChangeInTx,
  getLatestGateRevisions,
  generateReportETag,
  isETagMatch,
  deleteOperationalEvent,
  deleteOperationalEvents,
  calculateAuthoritativeMetrics,
} from '../lib/reportRevisionManager';
import {
  getFullCycleAnalytics,
  getCountReportAnalytics,
  getDurationReportAnalytics,
  getHolisticReportAnalytics,
  resolveGateHierarchyLabel
} from '../lib/cycleReportService';
import {
  exportCompleteLogExcel,
  exportCompleteLogPdf,
  exportCompleteLogCsv,
  exportCycleExcel,
  exportCyclePdf,
  exportCycleCsv,
  exportCountExcel,
  exportCountPdf,
  exportCountCsv,
  exportHolisticExcel,
  exportHolisticPdf,
  exportHolisticCsv,
  exportDeviceMappingExcel,
  exportDeviceMappingPdf,
  exportDeviceMappingCsv,
  exportAttendanceExcel,
  exportAttendancePdf,
  exportAttendanceCsv,
  exportAttendanceExceptionExcel,
  exportAttendanceExceptionPdf,
  exportAttendanceExceptionCsv,
  DeviceMappingReportData,
  DeviceMappingReportRow
} from '../lib/reportExporter';
import {
  getAttendanceReportData,
  getAttendanceExceptionReportData,
} from '../lib/attendanceReportService';

const router = Router();
router.use(authenticate);

/**
 * Format duration in seconds to human readable string: e.g. "2h 15m 30s"
 */
function formatDurationHuman(seconds: number | null | undefined): string {
  if (!seconds || seconds <= 0) return '0s';
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor((seconds % 3600) / 60);
  const secs = seconds % 60;

  const parts: string[] = [];
  if (hours > 0) parts.push(`${hours}h`);
  if (minutes > 0) parts.push(`${minutes}m`);
  if (secs > 0 || parts.length === 0) parts.push(`${secs}s`);

  return parts.join(' ');
}

/**
 * Helper to resolve user's authorized scope groups and gate IDs
 */
async function resolveUserAccess(req: AuthRequest) {
  const isDeveloper = isDeveloperUser(req.user);

  // Role-based gate access (no scope groups)
  const whereClause = await buildUserGateWhereClause(req.user, prisma);
  const accessibleGates = await prisma.lCGate.findMany({
    where: whereClause,
    select: { id: true, lcNumber: true, locationName: true, name: true, zone: true, division: true }
  });
  const accessibleGateIds = accessibleGates.map(g => g.id);

  // Present as a single virtual cluster so existing frontend keeps working
  const pseudoGroup: any = {
    id: 0,
    name: 'Assigned LC Gates',
    color: '#0B3C7A',
    parentId: null,
    parent: null,
    gates: accessibleGates.map(g => ({ gate: g })),
    _count: { gates: accessibleGates.length }
  };

  return {
    isDeveloper,
    hasAssignedScopes: false,
    accessibleScopeIds: [],
    accessibleGroups: accessibleGateIds.length > 0 ? [pseudoGroup] : [],
    accessibleGateIds,
  };
}

async function resolveFilteredGateIds(
  access: Awaited<ReturnType<typeof resolveUserAccess>>,
  requestedScopeGroupIdsParam?: string | null,
  requestedGateIdsParam?: string | null
): Promise<{ targetGateIds: number[]; targetScopeGroupIds: number[] }> {
  // Role-based: pool is all accessible gates (no scope groups)
  let poolGateIds: number[] = access.accessibleGateIds;

  // Filter down by requested gateIds if specified
  let targetGateIds: number[] = poolGateIds;

  if (requestedGateIdsParam && requestedGateIdsParam !== 'all') {
    const parsedGateIds = requestedGateIdsParam
      .split(',')
      .map(s => parseInt(s.trim(), 10))
      .filter(n => !isNaN(n));

    if (access.isDeveloper) {
      targetGateIds = parsedGateIds;
    } else {
      targetGateIds = parsedGateIds.filter(id => poolGateIds.includes(id));
    }
  }

  return { targetGateIds, targetScopeGroupIds: [] };
}


/**
 * 1. GET /api/v1/reports/clusters
 * Returns the hierarchical tree of clusters and their child gates accessible to the user
 */
router.get('/clusters', async (req: AuthRequest, res, next) => {
  try {
    const access = await resolveUserAccess(req);

    if (!access.isDeveloper && access.accessibleGateIds.length === 0) {
      return res.json({
        clusters: [],
        isDeveloper: false,
        message: 'No gates are assigned to your account. Please contact an administrator.'
      });
    }

    const clustersWithDetails = access.accessibleGroups.map(group => ({
      id: group.id,
      name: group.name,
      color: group.color || '#0B3C7A',
      parentId: group.parentId,
      parentName: group.parent?.name || null,
      gateCount: group.gates.length,
      gates: group.gates.map((l: any) => ({
        id: l.gate.id,
        lcNumber: l.gate.lcNumber,
        name: l.gate.name,
        locationName: l.gate.locationName,
        zone: l.gate.zone,
        division: l.gate.division,
        normalState: l.gate.normalState || 'NORMALLY_OPEN',
      }))
    }));

    const dirToken = await getDirectoryRevisionToken(
      req.user?.id || 0,
      access.accessibleScopeIds,
      access.isDeveloper
    );

    if (isETagMatch(req.headers['if-none-match'], dirToken)) {
      return res.status(304).set('ETag', dirToken).end();
    }

    res.set('ETag', dirToken).json({
      clusters: clustersWithDetails,
      isDeveloper: access.isDeveloper,
      directoryRevisionToken: dirToken,
    });
  } catch (error) {
    next(error);
  }
});

/**
 * 1b. GET /api/v1/reports/gates
 * Returns flat list of LC gates accessible to user (role-based)
 */
router.get('/gates', async (req: AuthRequest, res, next) => {
  try {
    const access = await resolveUserAccess(req);
    const whereClause = await buildUserGateWhereClause(req.user, prisma);
    const gates = await prisma.lCGate.findMany({
      where: whereClause,
      select: {
        id: true,
        lcNumber: true,
        name: true,
        locationName: true,
        zone: true,
        division: true,
        normalState: true,
        masters: {
          orderBy: { masterSequence: 'asc' },
          select: { id: true, masterSequence: true, serialNumber: true }
        }
      },
      orderBy: { lcNumber: 'asc' }
    });
    res.json({ gates, isDeveloper: access.isDeveloper });
  } catch (error) {
    next(error);
  }
});

function resolveQueryDateRange(query: any): {
  startDateStr: string;
  endDateStr: string;
  startUtc: Date;
  endUtc: Date;
} {
  const { defaultStart, defaultEnd } = getISTDateRangeDefaults(7);
  const singleDate = typeof query.date === 'string' && query.date ? query.date : undefined;
  const startDateStr = typeof query.startDate === 'string' && query.startDate
    ? query.startDate
    : (singleDate || defaultStart);
  const endDateStr = typeof query.endDate === 'string' && query.endDate
    ? query.endDate
    : (singleDate || defaultEnd);
  const { startUtc, endUtc } = getISTUtcDateBounds(startDateStr, endDateStr);
  return { startDateStr, endDateStr, startUtc, endUtc };
}

function serializeOperationalRecord(ev: any, gateMeta?: any) {
  const g = gateMeta || ev.gate || null;
  const normalState = ((ev.normalState || g?.normalState || 'NORMALLY_OPEN').toString().toUpperCase() === 'NORMALLY_CLOSED')
    ? 'NORMALLY_CLOSED'
    : 'NORMALLY_OPEN';
  const openedDateObj = ev.openedAt ? new Date(ev.openedAt) : null;
  const closedDateObj = ev.closedAt ? new Date(ev.closedAt) : null;
  return {
    id: ev.eventId ?? ev.id,
    gateId: ev.gateId,
    masterId: ev.masterId || null,
    masterSerial: ev.masterSerial || null,
    thingName: ev.thingName || null,
    lcNumber: g?.lcNumber || null,
    gateName: g?.name || g?.locationName || null,
    locationName: g?.locationName || null,
    zone: g?.zone || null,
    division: g?.division || null,
    normalState,
    firstLabel: ev.firstLabel || (normalState === 'NORMALLY_CLOSED' ? 'OPEN' : 'CLOSE'),
    secondLabel: ev.secondLabel || (normalState === 'NORMALLY_CLOSED' ? 'CLOSE' : 'OPEN'),
    scopeGroupName: g ? resolveGateHierarchyLabel(g) : null,
    scopeGroupColor: '#0B3C7A',
    openedAt: openedDateObj ? openedDateObj.toISOString() : new Date().toISOString(),
    closedAt: closedDateObj ? closedDateObj.toISOString() : null,
    openedDateIst: openedDateObj ? getISTDateString(openedDateObj) : null,
    openedTimeIst: openedDateObj ? formatISTTimeString(openedDateObj) : null,
    closedDateIst: closedDateObj ? getISTDateString(closedDateObj) : null,
    closedTimeIst: closedDateObj ? formatISTTimeString(closedDateObj) : null,
    durationSeconds: ev.durationSeconds,
    durationFormatted: ev.durationSeconds ? formatDurationHuman(ev.durationSeconds) : 'Ongoing (Open)',
    status: ev.status,
    openedBy: ev.openedBy,
    closedBy: ev.closedBy,
    trainNumber: ev.trainNumber,
    remarks: ev.remarks,
  };
}

/**
 * Core query helper to fetch operational events with date range, multi-scope, multi-gate, and filters
 */
async function fetchFilteredOperationalEvents(req: AuthRequest, dbClient: any = prisma) {
  const access = await resolveUserAccess(req);
  const client = (dbClient?.lCGateEvent ? dbClient : prisma) as typeof prisma;

  if (!access.isDeveloper && access.accessibleGateIds.length === 0) {
    return {
      access,
      targetGateIds: [],
      targetScopeGroupIds: [],
      startDateStr: '',
      endDateStr: '',
      metrics: {
        totalOperations: 0,
        totalDurationSeconds: 0,
        totalDurationFormatted: '0s',
        avgDurationSeconds: 0,
        avgDurationFormatted: '0s',
        extendedDelaysCount: 0,
        currentlyOpenCount: 0,
        reportingGatesCount: 0
      },
      events: []
    };
  }

  const scopeGroupIdsParam = (req.query.scopeGroupIds || req.query.scopeGroupId) as string | undefined;
  const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;

  const { targetGateIds, targetScopeGroupIds } = await resolveFilteredGateIds(
    access,
    scopeGroupIdsParam,
    gateIdsParam
  );

  // Parse Date Range in IST (Default: Last 7 Days)
  const { startDateStr, endDateStr, startUtc, endUtc } = resolveQueryDateRange(req.query);

  // Filters
  const statusFilter = typeof req.query.status === 'string' ? req.query.status.toUpperCase() : 'ALL';
  const shiftFilter = typeof req.query.shift === 'string' ? req.query.shift.toUpperCase() : 'ALL';
  const searchQuery = typeof req.query.search === 'string' ? req.query.search.trim().toLowerCase() : '';
  const sortBy = typeof req.query.sortBy === 'string' ? req.query.sortBy : 'openedAt';
  const sortOrder = req.query.sortOrder === 'asc' ? 'asc' : 'desc';

  if (targetGateIds.length === 0) {
    return {
      access,
      targetGateIds: [],
      targetScopeGroupIds,
      startDateStr,
      endDateStr,
      metrics: {
        totalOperations: 0,
        totalDurationSeconds: 0,
        totalDurationFormatted: '0s',
        avgDurationSeconds: 0,
        avgDurationFormatted: '0s',
        extendedDelaysCount: 0,
        currentlyOpenCount: 0,
        reportingGatesCount: 0
      },
      events: []
    };
  }

  const masterIdParam = typeof req.query.masterId === 'string' && req.query.masterId !== 'all'
    ? parseInt(req.query.masterId, 10)
    : null;

  const whereClause: any = {
    gateId: { in: targetGateIds },
    openedAt: {
      gte: startUtc,
      lte: endUtc
    }
  };

  if (masterIdParam && !isNaN(masterIdParam)) {
    whereClause.masterId = masterIdParam;
  }

  if (statusFilter !== 'ALL') {
    whereClause.status = statusFilter;
  }

  // Bug 3.2 fix: scope historical telemetry backfill to targetGateIds only (and skip if no telemetry rows exist)
  const existingCount = await prisma.lCGateEvent.count({
    where: { gateId: { in: targetGateIds } }
  });
  if (existingCount === 0 && targetGateIds.length > 0) {
    const telemetryCount = await prisma.deviceTelemetry.count({
      where: { deviceRegistry: { gateId: { in: targetGateIds } } },
    });
    if (telemetryCount > 0) {
      for (const gId of targetGateIds) {
        await syncHistoricalTelemetryEvents(gId);
      }
    }
  }

  // Fetch raw events with Gate and Scope Group associations
  const rawEvents = await client.lCGateEvent.findMany({
    where: whereClause,
    include: {
      gate: {
        select: {
          id: true,
          lcNumber: true,
          locationName: true,
          name: true,
          zone: true,
          division: true,
          normalState: true,
          station: { select: { name: true, code: true } },
        }
      }
    },
    orderBy: {
      [sortBy === 'durationSeconds' ? 'durationSeconds' : 'openedAt']: sortOrder
    }
  });

  // Transform rawEvents per gate according to gate.normalState:
  // - NORMALLY_OPEN (default): pair consecutive events into CLOSE -> OPEN cycles
  // - NORMALLY_CLOSED: keep OPEN -> CLOSE cycles as-is
  const groupedByGateMaster = new Map<string, any[]>();
  for (const ev of rawEvents) {
    const key = `${ev.gateId}:${ev.masterId ?? ev.thingName ?? 'default'}`;
    if (!groupedByGateMaster.has(key)) groupedByGateMaster.set(key, []);
    groupedByGateMaster.get(key)!.push(ev);
  }

  const normalizedEvents: any[] = [];
  for (const group of groupedByGateMaster.values()) {
    const gState = ((group[0]?.gate?.normalState || 'NORMALLY_OPEN').toString().toUpperCase() === 'NORMALLY_CLOSED')
      ? 'NORMALLY_CLOSED'
      : 'NORMALLY_OPEN';
    if (gState === 'NORMALLY_CLOSED') {
      for (const ev of group) {
        normalizedEvents.push({
          ...ev,
          normalState: 'NORMALLY_CLOSED',
          firstLabel: 'OPEN',
          secondLabel: 'CLOSE',
        });
      }
      continue;
    }

    const asc = [...group].sort((a, b) => new Date(a.openedAt).getTime() - new Date(b.openedAt).getTime());
    for (let i = 0; i < asc.length - 1; i++) {
      const closeEv = asc[i];
      const nextOpenEv = asc[i + 1];
      if (!closeEv.closedAt || !nextOpenEv.openedAt) continue;
      const closeTime = new Date(closeEv.closedAt);
      const openTime = new Date(nextOpenEv.openedAt);
      if (openTime.getTime() < closeTime.getTime()) continue;
      const durationSeconds = Math.max(0, Math.round((openTime.getTime() - closeTime.getTime()) / 1000));
      normalizedEvents.push({
        ...closeEv,
        openedAt: closeTime,
        closedAt: openTime,
        durationSeconds,
        status: 'CLOSED',
        normalState: 'NORMALLY_OPEN',
        firstLabel: 'CLOSE',
        secondLabel: 'OPEN',
      });
    }
    if (asc.length > 0) {
      const lastEv = asc[asc.length - 1];
      if (lastEv.closedAt) {
        const closeTime = new Date(lastEv.closedAt);
        const elapsed = Math.max(0, Math.round((Date.now() - closeTime.getTime()) / 1000));
        normalizedEvents.push({
          ...lastEv,
          openedAt: closeTime,
          closedAt: null,
          durationSeconds: elapsed,
          status: 'OPEN',
          normalState: 'NORMALLY_OPEN',
          firstLabel: 'CLOSE',
          secondLabel: 'OPEN',
        });
      }
    }
  }

  if (sortBy === 'durationSeconds') {
    normalizedEvents.sort((a, b) => sortOrder === 'asc'
      ? (a.durationSeconds || 0) - (b.durationSeconds || 0)
      : (b.durationSeconds || 0) - (a.durationSeconds || 0));
  } else {
    normalizedEvents.sort((a, b) => sortOrder === 'asc'
      ? new Date(a.openedAt).getTime() - new Date(b.openedAt).getTime()
      : new Date(b.openedAt).getTime() - new Date(a.openedAt).getTime());
  }

  // Filter by Shift and Search query in memory
  let filteredEvents = normalizedEvents.filter(ev => {
    // Shift filter (IST)
    if (shiftFilter !== 'ALL') {
      const istHour = getISTHour(new Date(ev.openedAt));
      if (shiftFilter === 'MORNING' && (istHour < 6 || istHour >= 14)) return false;
      if (shiftFilter === 'EVENING' && (istHour < 14 || istHour >= 22)) return false;
      if (shiftFilter === 'NIGHT' && (istHour >= 6 && istHour < 22)) return false;
    }

    // Search query
    if (searchQuery) {
      const matchLc = ev.gate.lcNumber.toLowerCase().includes(searchQuery);
      const matchLoc = (ev.gate.locationName || '').toLowerCase().includes(searchQuery);
      const matchName = (ev.gate.name || '').toLowerCase().includes(searchQuery);
      const matchMaster = (ev.masterSerial || '').toLowerCase().includes(searchQuery);
      const matchThing = (ev.thingName || '').toLowerCase().includes(searchQuery);

      if (!matchLc && !matchLoc && !matchName && !matchMaster && !matchThing) {
        return false;
      }
    }

    return true;
  });

  // In-memory sort for non-DB direct fields
  if (sortBy === 'lcNumber') {
    filteredEvents.sort((a, b) => {
      const cmp = a.gate.lcNumber.localeCompare(b.gate.lcNumber);
      return sortOrder === 'asc' ? cmp : -cmp;
    });
  } else if (sortBy === 'closedAt') {
    filteredEvents.sort((a, b) => {
      const timeA = a.closedAt ? new Date(a.closedAt).getTime() : 0;
      const timeB = b.closedAt ? new Date(b.closedAt).getTime() : 0;
      return sortOrder === 'asc' ? timeA - timeB : timeB - timeA;
    });
  } else if (sortBy === 'status') {
    filteredEvents.sort((a, b) => {
      const cmp = (a.status || '').localeCompare(b.status || '');
      return sortOrder === 'asc' ? cmp : -cmp;
    });
  }

  // Compute KPI metrics
  const totalOperations = filteredEvents.length;
  let totalDurationSeconds = 0;
  let extendedDelaysCount = 0;
  let currentlyOpenCount = 0;

  filteredEvents.forEach(ev => {
    if (ev.durationSeconds) totalDurationSeconds += ev.durationSeconds;
    if (ev.status === 'EXTENDED_DELAY') extendedDelaysCount += 1;
    if (ev.status === 'OPEN') currentlyOpenCount += 1;
  });

  const avgDurationSeconds = totalOperations > 0 ? Math.round(totalDurationSeconds / totalOperations) : 0;

  const metrics = {
    totalOperations,
    totalDurationSeconds,
    totalDurationFormatted: formatDurationHuman(totalDurationSeconds),
    avgDurationSeconds,
    avgDurationFormatted: formatDurationHuman(avgDurationSeconds),
    extendedDelaysCount,
    currentlyOpenCount,
    reportingGatesCount: new Set(filteredEvents.map(e => e.gateId)).size
  };

  return {
    access,
    targetGateIds,
    targetScopeGroupIds,
    startDateStr,
    endDateStr,
    metrics,
    events: filteredEvents
  };
}

/**
 * 2. GET /api/v1/reports/records (and alias /daily-records)
 * Fetches filtered operational records and KPIs for date range, multiple scope groups and gates.
 * Supports conditional HTTP 304 revalidation via high-efficiency transactional ETags.
 */
const handleGetRecords = async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);

    if (!access.isDeveloper && access.accessibleGateIds.length === 0) {
      return res.json({
        dateRange: { startDate: '', endDate: '' },
        filters: { scopeGroupIds: [], gateIds: [], selectedGatesCount: 0, selectedScopeGroupsCount: 0 },
        metrics: {
          totalOperations: 0,
          totalDurationSeconds: 0,
          totalDurationFormatted: '0s',
          avgDurationSeconds: 0,
          avgDurationFormatted: '0s',
          extendedDelaysCount: 0,
          currentlyOpenCount: 0,
          reportingGatesCount: 0,
        },
        records: [],
      });
    }

    const scopeGroupIdsParam = (req.query.scopeGroupIds || req.query.scopeGroupId) as string | undefined;
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;

    const { targetGateIds, targetScopeGroupIds } = await resolveFilteredGateIds(
      access,
      scopeGroupIdsParam,
      gateIdsParam
    );

    // Parse Date Range in IST (Default: Last 7 Days)
    const { startDateStr, endDateStr, startUtc: sUtc, endUtc: eUtc } = resolveQueryDateRange(req.query);

    const statusFilter = typeof req.query.status === 'string' ? req.query.status.toUpperCase() : 'ALL';
    const shiftFilter = typeof req.query.shift === 'string' ? req.query.shift.toUpperCase() : 'ALL';
    const searchQuery = typeof req.query.search === 'string' ? req.query.search.trim().toLowerCase() : '';
    const sortBy = typeof req.query.sortBy === 'string' ? req.query.sortBy : 'openedAt';
    const sortOrder = req.query.sortOrder === 'asc' ? 'asc' : 'desc';
    const masterIdParam = typeof req.query.masterId === 'string' ? req.query.masterId.trim() : '';
    const limitKey = typeof req.query.limit === 'string' ? req.query.limit.trim() : '300';

    // 1. Construct canonical query string (Bug 3.1 fix: include masterId and limit)
    const canonicalParams = [
      `scopeGroupIds=${targetScopeGroupIds.slice().sort((a, b) => a - b).join(',')}`,
      `gateIds=${targetGateIds.slice().sort((a, b) => a - b).join(',')}`,
      `startDate=${startDateStr}`,
      `endDate=${endDateStr}`,
      `status=${statusFilter}`,
      `shift=${shiftFilter}`,
      `search=${searchQuery}`,
      `sortBy=${sortBy}`,
      `sortOrder=${sortOrder}`,
      `masterId=${masterIdParam}`,
      `limit=${limitKey}`,
    ].join('|');

    // 2. Generate ETag via atomic AppSetting key lookups (Zero LCGateEvent row scans)
    const etag = await generateReportETag(
      req.user?.id || 0,
      targetGateIds,
      access.accessibleScopeIds,
      canonicalParams
    );

    // 3. Conditional Cache Validation (HTTP 304 via RFC 7232 matcher)
    if (isETagMatch(req.headers['if-none-match'], etag)) {
      return res.status(304).set('ETag', etag).end();
    }

    // 4. Cache Miss: Fetch records and compute metrics directly without blocking transaction lock
    const data = await fetchFilteredOperationalEvents(req, prisma);

    const latestEvent = await prisma.lCGateEvent.findFirst({
      where: { gateId: { in: data.targetGateIds } },
      orderBy: [{ updatedAt: 'desc' }, { id: 'desc' }],
      select: { updatedAt: true, id: true },
    });

    const latestTombstone = await prisma.lCGateEventTombstone.findFirst({
      where: { gateId: { in: data.targetGateIds } },
      orderBy: { id: 'desc' },
      select: { id: true },
    });

    // Compute snapshot ETag using AppSetting
    const snapshotETag = await generateReportETag(
      req.user?.id || 0,
      data.targetGateIds,
      access.accessibleScopeIds,
      canonicalParams,
      prisma
    );

    // Fetch gate revisions map for serialized change-log sync
    const gateRevisions = await getLatestGateRevisions(data.targetGateIds, prisma);

    // Check whether target gates have unclosed events within the requested IST date window
    const unclosedCount = await prisma.lCGateEvent.count({
      where: {
        gateId: { in: data.targetGateIds },
        openedAt: { gte: sUtc, lte: eUtc },
        status: 'OPEN',
      },
    });
    const hasUnclosedEvents = unclosedCount > 0;

    const cursor = {
      eventCursorTime: latestEvent ? latestEvent.updatedAt.toISOString() : new Date(0).toISOString(),
      eventCursorId: latestEvent ? latestEvent.id : 0,
      tombstoneCursorId: latestTombstone ? latestTombstone.id.toString() : '0',
      gateRevisions,
      hasUnclosedEvents,
      serverTime: new Date().toISOString(),
    };

    // Slice records for mobile UI efficiency (default 300 records) while computing full metrics over all events
    const limitParam = req.query.limit as string | undefined;
    const recordsLimit = limitParam === 'all' ? data.events.length : (limitParam ? parseInt(limitParam, 10) : 300);
    const slicedEvents = data.events.slice(0, recordsLimit);

    res.set('ETag', snapshotETag).json({
      dateRange: {
        startDate: data.startDateStr,
        endDate: data.endDateStr,
      },
      filters: {
        scopeGroupIds: data.targetScopeGroupIds,
        gateIds: data.targetGateIds,
        selectedGatesCount: data.targetGateIds.length,
        selectedScopeGroupsCount: data.targetScopeGroupIds.length,
      },
      cursor,
      metrics: data.metrics,
      totalRecordsCount: data.events.length,
      returnedRecordsCount: slicedEvents.length,
      records: slicedEvents.map(ev => serializeOperationalRecord(ev))
    });
  } catch (error) {
    next(error);
  }
};

router.get('/records', handleGetRecords);
router.get('/daily-records', handleGetRecords);

function parseMetricsExtraFilters(query: any): { searchQuery?: string; masterId?: number | null } {
  const searchQuery = typeof query.search === 'string' && query.search.trim().length > 0
    ? query.search.trim()
    : undefined;
  const rawMaster = typeof query.masterId === 'string' && query.masterId !== 'all'
    ? parseInt(query.masterId, 10)
    : null;
  const masterId = rawMaster !== null && !isNaN(rawMaster) ? rawMaster : null;
  return { searchQuery, masterId };
}

/**
 * 2b. GET /api/v1/reports/records/changes
 * Incremental Synchronization Endpoint
 * Provides dual-stream delta synchronization:
 *   Stream A: Operational event upserts via composite cursor (eventCursorTime, eventCursorId)
 *   Stream B: Tombstone deletions via monotonic cursor (tombstoneCursorId)
 */
router.get('/records/changes', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;

    const { targetGateIds } = await resolveFilteredGateIds(
      access,
      req.query.scopeGroupIds as string | undefined,
      gateIdsParam
    );

    if (targetGateIds.length === 0) {
      return res.json({
        requiresFullSync: true,
        resyncReason: 'GATE_REVOKED',
        events: [],
        deletions: [],
        hasMoreEvents: false,
        hasMoreTombstones: false,
        nextEventCursor: { time: new Date(0).toISOString(), id: 0 },
        nextTombstoneCursorId: '0',
        gateRevisions: {},
        authoritativeMetrics: {
          totalOperations: 0,
          totalDurationSeconds: 0,
          avgDurationSeconds: 0,
          extendedDelaysCount: 0,
          currentlyOpenCount: 0,
        },
        serverTime: new Date().toISOString(),
      });
    }

    const limitEvents = Math.min(Math.max(parseInt(req.query.limitEvents as string, 10) || 50, 1), 100);

    // 0. Transactionally Serialized ChangeLog Sync Stream (when gateRevisions is passed)
    const gateRevisionsParam = req.query.gateRevisions;
    let clientGateRevs: Map<number, bigint> | null = null;
    if (typeof gateRevisionsParam === 'string' && gateRevisionsParam.trim()) {
      clientGateRevs = new Map();
      const trimmed = gateRevisionsParam.trim();
      if (trimmed.startsWith('{')) {
        try {
          const parsed = JSON.parse(trimmed);
          for (const [k, v] of Object.entries(parsed)) {
            const gid = parseInt(k, 10);
            if (!isNaN(gid)) {
              clientGateRevs.set(gid, BigInt(String(v)));
            }
          }
        } catch {}
      } else {
        const parts = trimmed.split(',');
        for (const p of parts) {
          const [k, v] = p.split(':');
          const gid = parseInt(k, 10);
          if (!isNaN(gid) && v && /^\d+$/.test(v.trim())) {
            clientGateRevs.set(gid, BigInt(v.trim()));
          }
        }
      }
    }

    // Check if explicitly requested gate IDs contain revoked gates
    if (gateIdsParam && gateIdsParam !== 'all' && !access.isDeveloper) {
      const parsedIds = gateIdsParam.split(',').map(s => parseInt(s.trim(), 10)).filter(n => !isNaN(n));
      if (parsedIds.some(id => !access.accessibleGateIds.includes(id))) {
        return res.json({
          requiresFullSync: true,
          resyncReason: 'GATE_REVOKED',
          events: [],
          deletions: [],
          hasMoreEvents: false,
          hasMoreTombstones: false,
          gateRevisions: {},
          authoritativeMetrics: {
            totalOperations: 0,
            totalDurationSeconds: 0,
            avgDurationSeconds: 0,
            extendedDelaysCount: 0,
            currentlyOpenCount: 0,
          },
          serverTime: new Date().toISOString(),
        });
      }
    }

    if (clientGateRevs && clientGateRevs.size > 0) {
      // Security Check: If client cursor contains gates no longer authorized for this user
      if (!access.isDeveloper) {
        for (const gid of clientGateRevs.keys()) {
          if (!access.accessibleGateIds.includes(gid)) {
            return res.json({
              requiresFullSync: true,
              resyncReason: 'GATE_REVOKED',
              events: [],
              deletions: [],
              hasMoreEvents: false,
              hasMoreTombstones: false,
              gateRevisions: {},
              authoritativeMetrics: {
                totalOperations: 0,
                totalDurationSeconds: 0,
                avgDurationSeconds: 0,
                extendedDelaysCount: 0,
                currentlyOpenCount: 0,
              },
              serverTime: new Date().toISOString(),
            });
          }
        }
      }

      const whereConditions = targetGateIds.map(gid => ({
        gateId: gid,
        gateRevision: { gt: clientGateRevs!.get(gid) || 0n },
      }));

      const changeLogRecords = await prisma.lCGateEventChangeLog.findMany({
        where: {
          OR: whereConditions,
        },
        orderBy: [
          { gateRevision: 'asc' },
          { id: 'asc' },
        ],
        take: limitEvents + 1,
      });

      const hasMore = changeLogRecords.length > limitEvents;
      const batch = hasMore ? changeLogRecords.slice(0, limitEvents) : changeLogRecords;

      const neededGateIds = Array.from(new Set(batch.map(b => b.gateId)));
      const gatesData = neededGateIds.length > 0 ? await prisma.lCGate.findMany({
        where: { id: { in: neededGateIds } },
        select: {
          id: true,
          lcNumber: true,
          name: true,
          locationName: true,
          zone: true,
          division: true,
          station: { select: { name: true, code: true } },
        },
      }) : [];
      const gateMap = new Map(gatesData.map(g => [g.id, g]));

      const events: any[] = [];
      const deletions: number[] = [];
      const nextGateRevisions: Record<string, string> = {};
      for (const gid of targetGateIds) {
        nextGateRevisions[gid.toString()] = (clientGateRevs.get(gid) || 0n).toString();
      }

      for (const rec of batch) {
        const curRev = BigInt(nextGateRevisions[rec.gateId.toString()] || '0');
        if (rec.gateRevision > curRev) {
          nextGateRevisions[rec.gateId.toString()] = rec.gateRevision.toString();
        }

        if (rec.opType === 'DELETE') {
          deletions.push(rec.eventId);
        } else {
          events.push(serializeOperationalRecord(rec, gateMap.get(rec.gateId)));
        }
      }

      const authoritativeMetrics = await calculateAuthoritativeMetrics(
        targetGateIds,
        req.query.startDate as string,
        req.query.endDate as string,
        typeof req.query.shift === 'string' ? req.query.shift.toUpperCase() : 'ALL',
        typeof req.query.status === 'string' ? req.query.status.toUpperCase() : 'ALL',
        parseMetricsExtraFilters(req.query)
      );

      // Check whether target gates still have any unclosed events in the IST date range
      const qStartDate = typeof req.query.startDate === 'string' && req.query.startDate ? req.query.startDate : '';
      const qEndDate = typeof req.query.endDate === 'string' && req.query.endDate ? req.query.endDate : '';
      const { startUtc: chSUtc, endUtc: chEUtc } =
        qStartDate && qEndDate
          ? getISTUtcDateBounds(qStartDate, qEndDate)
          : { startUtc: new Date(0), endUtc: new Date() };
      const unclosedInWindow = await prisma.lCGateEvent.count({
        where: {
          gateId: { in: targetGateIds },
          openedAt: { gte: chSUtc, lte: chEUtc },
          status: 'OPEN',
        },
      });
      const hasUnclosedEvents = unclosedInWindow > 0;

      return res.json({
        requiresFullSync: false,
        events,
        deletions,
        hasMoreEvents: hasMore,
        hasMoreTombstones: false,
        gateRevisions: nextGateRevisions,
        hasUnclosedEvents,
        authoritativeMetrics,
        serverTime: new Date().toISOString(),
      });
    }

    // 1. Parse Event Cursor: (time, id)
    let eventCursorTime = new Date(0);
    if (typeof req.query.eventCursorTime === 'string' && req.query.eventCursorTime) {
      const parsed = Date.parse(req.query.eventCursorTime);
      if (!isNaN(parsed)) eventCursorTime = new Date(parsed);
    }
    const eventCursorId = parseInt(req.query.eventCursorId as string, 10) || 0;

    // Transaction commit safety buffer: caller-configurable lookback window (up to 300s)
    // When specified via ?overlapMs=..., allows clients to look back across concurrent in-flight transactions.
    const overlapMsParam = typeof req.query.overlapMs === 'string' ? parseInt(req.query.overlapMs, 10) : 0;
    const overlapMs = Math.max(0, Math.min(isNaN(overlapMsParam) ? 0 : overlapMsParam, 300000));
    const effectiveEventCursorTime = (eventCursorTime.getTime() > 0 && overlapMs > 0)
      ? new Date(Math.max(0, eventCursorTime.getTime() - overlapMs))
      : eventCursorTime;

    // 2. Parse Tombstone Cursor: BigInt (validate string input)
    let tombstoneCursorId = 0n;
    if (typeof req.query.tombstoneCursorId === 'string' && req.query.tombstoneCursorId) {
      const sanitized = req.query.tombstoneCursorId.trim();
      if (/^\d+$/.test(sanitized)) {
        try {
          tombstoneCursorId = BigInt(sanitized);
        } catch {
          tombstoneCursorId = 0n;
        }
      }
    }

    // 3. Limits
    const limitTombstones = Math.min(Math.max(parseInt(req.query.limitTombstones as string, 10) || 100, 1), 200);

    // 4. Tombstone Expiration Watermark Check (including empty tombstone table after purge)
    const purgedSetting = await prisma.appSetting.findUnique({
      where: { key: 'TOMBSTONE_PURGED_WATERMARK' },
      select: { value: true },
    });
    const purgedWatermarkId = purgedSetting && /^\d+$/.test(purgedSetting.value) ? BigInt(purgedSetting.value) : 0n;

    const oldestTombstone = await prisma.lCGateEventTombstone.findFirst({
      where: { gateId: { in: targetGateIds } },
      orderBy: { id: 'asc' },
      select: { id: true },
    });

    const effectiveOldestWatermark = oldestTombstone
      ? oldestTombstone.id
      : (purgedWatermarkId > 0n ? purgedWatermarkId : null);

    if (effectiveOldestWatermark && tombstoneCursorId > 0n && tombstoneCursorId < effectiveOldestWatermark) {
      return res.json({
        requiresFullSync: true,
        resyncReason: 'TOMBSTONE_CURSOR_EXPIRED',
        events: [],
        deletions: [],
        hasMoreEvents: false,
        hasMoreTombstones: false,
        nextEventCursor: { time: eventCursorTime.toISOString(), id: eventCursorId },
        nextTombstoneCursorId: effectiveOldestWatermark.toString(),
        authoritativeMetrics: await calculateAuthoritativeMetrics(
          targetGateIds,
          req.query.startDate as string,
          req.query.endDate as string,
          typeof req.query.shift === 'string' ? req.query.shift.toUpperCase() : 'ALL',
          typeof req.query.status === 'string' ? req.query.status.toUpperCase() : 'ALL',
          parseMetricsExtraFilters(req.query)
        ),
        serverTime: new Date().toISOString(),
      });
    }

    // 5. Query Stream A: Events (updatedAt ASC, id ASC)
    const rawEvents = await prisma.lCGateEvent.findMany({
      where: {
        gateId: { in: targetGateIds },
        OR: [
          { updatedAt: { gt: effectiveEventCursorTime } },
          { updatedAt: effectiveEventCursorTime, id: { gt: effectiveEventCursorTime.getTime() === eventCursorTime.getTime() ? eventCursorId : 0 } },
        ],
      },
      include: {
        gate: {
          select: {
            id: true,
            lcNumber: true,
            locationName: true,
            name: true,
            zone: true,
            division: true,
            station: { select: { name: true, code: true } },
          },
        },
      },
      orderBy: [{ updatedAt: 'asc' }, { id: 'asc' }],
      take: limitEvents + 1,
    });

    const hasMoreEvents = rawEvents.length > limitEvents;
    const eventsBatch = hasMoreEvents ? rawEvents.slice(0, limitEvents) : rawEvents;

    const lastEvent = eventsBatch[eventsBatch.length - 1];
    let nextEventCursor = { time: eventCursorTime.toISOString(), id: eventCursorId };

    if (lastEvent) {
      if (lastEvent.updatedAt.getTime() > eventCursorTime.getTime()) {
        nextEventCursor = { time: lastEvent.updatedAt.toISOString(), id: lastEvent.id };
      } else if (lastEvent.updatedAt.getTime() === eventCursorTime.getTime()) {
        nextEventCursor = { time: lastEvent.updatedAt.toISOString(), id: Math.max(lastEvent.id, eventCursorId) };
      } else {
        // Event lies in overlap buffer window: preserve current cursor forward watermark
        nextEventCursor = { time: eventCursorTime.toISOString(), id: eventCursorId };
      }
    }

    const formattedEvents = eventsBatch.map((ev) => ({
      id: ev.id,
      gateId: ev.gateId,
      lcNumber: ev.gate.lcNumber,
      gateName: ev.gate.name || ev.gate.locationName,
      locationName: ev.gate.locationName,
      zone: ev.gate.zone,
      division: ev.gate.division,
      scopeGroupName: resolveGateHierarchyLabel(ev.gate),
      scopeGroupColor: '#0B3C7A',
      openedAt: ev.openedAt.toISOString(),
      closedAt: ev.closedAt ? ev.closedAt.toISOString() : null,
      durationSeconds: ev.durationSeconds,
      durationFormatted: ev.durationSeconds ? formatDurationHuman(ev.durationSeconds) : 'Ongoing (Open)',
      status: ev.status,
      openedBy: ev.openedBy,
      closedBy: ev.closedBy,
      trainNumber: ev.trainNumber,
      remarks: ev.remarks,
    }));

    // 6. Query Stream B: Tombstones (id ASC)
    const rawTombstones = await prisma.lCGateEventTombstone.findMany({
      where: {
        gateId: { in: targetGateIds },
        id: { gt: tombstoneCursorId },
      },
      select: { id: true, eventId: true },
      orderBy: { id: 'asc' },
      take: limitTombstones + 1,
    });

    const hasMoreTombstones = rawTombstones.length > limitTombstones;
    const tombstonesBatch = hasMoreTombstones ? rawTombstones.slice(0, limitTombstones) : rawTombstones;

    const lastTombstone = tombstonesBatch[tombstonesBatch.length - 1];
    const nextTombstoneCursorId = lastTombstone ? lastTombstone.id.toString() : tombstoneCursorId.toString();

    // 7. Authoritative KPI Metrics Snapshot across full database
    const authoritativeMetrics = await calculateAuthoritativeMetrics(
      targetGateIds,
      req.query.startDate as string,
      req.query.endDate as string,
      typeof req.query.shift === 'string' ? req.query.shift.toUpperCase() : 'ALL',
      typeof req.query.status === 'string' ? req.query.status.toUpperCase() : 'ALL',
      parseMetricsExtraFilters(req.query)
    );

    return res.json({
      requiresFullSync: false,
      events: formattedEvents,
      nextEventCursor,
      hasMoreEvents,
      deletions: tombstonesBatch.map((t) => t.eventId),
      nextTombstoneCursorId,
      hasMoreTombstones,
      authoritativeMetrics,
      serverTime: new Date().toISOString(),
    });
  } catch (error) {
    next(error);
  }
});

/**
 * 3. GET /api/v1/reports/cycle-analytics
 * Returns analytical cycle counts, durations, and daily breakdown per gate
 */
router.get('/cycle-analytics', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    if (!access.isDeveloper && access.accessibleGateIds.length === 0) {
      return res.json({
        startDate: '',
        endDate: '',
        overall: {
          totalCycles: 0,
          avgOpenSeconds: 0,
          avgOpenFormatted: '—',
          avgClosedSeconds: 0,
          avgClosedFormatted: '—',
          totalOpenSeconds: 0,
          totalOpenFormatted: '0s',
          totalClosedSeconds: 0,
          totalClosedFormatted: '0s',
          reportingGatesCount: 0,
          avgOpeningSeconds: 0,
          avgOpeningFormatted: '—',
          avgClosingSeconds: 0,
          avgClosingFormatted: '—'
        },
        gateReports: []
      });
    }

    const scopeGroupIdsParam = (req.query.scopeGroupIds || req.query.scopeGroupId) as string | undefined;
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;

    const { targetGateIds, targetScopeGroupIds } = await resolveFilteredGateIds(
      access,
      scopeGroupIdsParam,
      gateIdsParam
    );

    const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

    const analytics = await getFullCycleAnalytics({
      targetGateIds,
      targetScopeGroupIds,
      startDateStr,
      endDateStr
    });

    res.json(analytics);
  } catch (error) {
    next(error);
  }
});

/**
 * 4. GET /api/v1/reports/export
 * Downloads either Complete Log Report or Cycle Report as Excel (.xlsx), PDF (.pdf), or RFC-4180 CSV
 */

/**
 * GET /api/v1/reports/count
 * Returns operations count aggregated by Zone, Division, Station, and individual LC Gate
 */
router.get('/count', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
    const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

    const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

    const data = await getCountReportAnalytics({
      targetGateIds,
      startDateStr,
      endDateStr
    });

    res.json(data);
  } catch (error) {
    next(error);
  }
});

/**
 * GET /api/v1/reports/duration
 * Returns duration analysis (open vs closed, averages, extended delays, daily breakdown)
 */
router.get('/duration', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
    const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

    const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

    const data = await getDurationReportAnalytics({
      targetGateIds,
      startDateStr,
      endDateStr
    });

    res.json(data);
  } catch (error) {
    next(error);
  }
});
router.get('/cycle', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
    const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

    const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

    const data = await getDurationReportAnalytics({
      targetGateIds,
      startDateStr,
      endDateStr
    });

    res.json(data);
  } catch (error) {
    next(error);
  }
});

/**
 * GET /api/v1/reports/holistic
 * Management-level consolidated hierarchy combining Count and Duration metrics
 */
router.get('/holistic', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
    const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

    const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

    const data = await getHolisticReportAnalytics({
      targetGateIds,
      startDateStr,
      endDateStr
    });

    res.json(data);
  } catch (error) {
    next(error);
  }
});

/**
 * Helper to get compiled developer device mapping registry
 */
async function getDeviceMappingReportData(): Promise<DeviceMappingReportData> {
  const devices = await prisma.deviceRegistry.findMany({
    include: {
      gate: true,
      master: true,
    },
    orderBy: [
      { gateId: 'desc' },
      { thingName: 'asc' }
    ]
  });

  const trackedMasterIds = new Set<number>();
  const rows: DeviceMappingReportRow[] = [];
  let sNo = 1;

  for (const d of devices) {
    if (d.masterId) trackedMasterIds.add(d.masterId);

    const gateText = d.gate
      ? `${d.gate.lcNumber}${d.gate.locationName ? ' (' + d.gate.locationName + ')' : ''}`
      : 'Unassigned';

    const divZoneText = d.gate
      ? `${d.gate.division || '-'} · ${d.gate.zone || '-'}`
      : '-';

    const masterText = d.master
      ? `${d.master.serialNumber} (#${d.master.id})`
      : (d.serialNumber || '-');

    const provider = d.simProvider?.trim() || '';
    const type = d.simType?.trim() || '';
    let simDetails = '-';
    if (provider && type) {
      simDetails = `${provider}-${type}`;
    } else if (provider) {
      simDetails = `${provider}-M2M`;
    } else if (type) {
      simDetails = type;
    }

    const iccid = d.iccid && d.iccid.trim().length > 0 ? d.iccid.trim() : '-';

    rows.push({
      sNo: sNo++,
      lcGateNumber: gateText,
      locationName: d.gate?.locationName || '',
      division: d.gate?.division || '-',
      zone: d.gate?.zone || '-',
      masterSerialNumber: masterText,
      masterId: d.masterId,
      awsIotThingName: d.thingName,
      simDetails,
      iccid
    });
  }

  // Also include any MasterUnits associated with gates that don't have a DeviceRegistry entry yet
  const mastersWithoutDevice = await prisma.masterUnit.findMany({
    where: {
      id: { notIn: Array.from(trackedMasterIds) }
    },
    include: {
      gate: true
    },
    orderBy: {
      id: 'asc'
    }
  });

  for (const m of mastersWithoutDevice) {
    const gateText = m.gate
      ? `${m.gate.lcNumber}${m.gate.locationName ? ' (' + m.gate.locationName + ')' : ''}`
      : 'Unassigned';

    const divZoneText = m.gate
      ? `${m.gate.division || '-'} · ${m.gate.zone || '-'}`
      : '-';

    rows.push({
      sNo: sNo++,
      lcGateNumber: gateText,
      locationName: m.gate?.locationName || '',
      division: m.gate?.division || '-',
      zone: m.gate?.zone || '-',
      masterSerialNumber: `${m.serialNumber} (#${m.id})`,
      masterId: m.id,
      awsIotThingName: 'Pending Provisioning',
      simDetails: '-',
      iccid: '-'
    });
  }

  return {
    generatedAt: new Date(),
    totalDevices: rows.length,
    rows
  };
}

/**
 * GET /api/v1/reports/device-mapping
 * Developer-only: Compiled LC Gate, Master Unit, AWS IoT Thing & SIM ICCID mapping
 */
router.get('/device-mapping', async (req: AuthRequest, res: Response, next: any) => {
  try {
    if (!isDeveloperUser(req.user)) {
      return res.status(403).json({ error: 'Access denied: Gate & Device Mapping is restricted to Developer role only' });
    }

    const data = await getDeviceMappingReportData();
    res.json(data);
  } catch (error) {
    next(error);
  }
});

/**
 * GET /api/v1/reports/attendance
 * Attendance Muster & Geofence telemetry report data
 */
router.get('/attendance', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
    const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

    if (!access.isDeveloper && access.accessibleGateIds.length === 0) {
      return res.json({
        startDateStr: (req.query.startDate as string) || getISTDateString(new Date()),
        endDateStr: (req.query.endDate as string) || getISTDateString(new Date()),
        metrics: {
          totalSessions: 0,
          completedSessions: 0,
          currentlyOnDuty: 0,
          lateSessions: 0,
          onTimePercentage: 100,
          totalDutyHoursFormatted: '0h 0m',
          reportingGatesCount: 0,
          reportingStaffCount: 0,
        },
        records: [],
      });
    }

    const { startDate, endDate, userId, shiftCode, status } = req.query;
    const filter = {
      startDate: startDate as string | undefined,
      endDate: endDate as string | undefined,
      gateId: targetGateIds.length === 1 ? targetGateIds[0] : undefined,
      gateIds: targetGateIds.length > 0 ? targetGateIds : undefined,
      userId: userId ? parseInt(userId as string, 10) : undefined,
      shiftCode: shiftCode as string | undefined,
      status: status as string | undefined,
    };
    const data = await getAttendanceReportData(filter, req.user);
    res.json(data);
  } catch (error) {
    next(error);
  }
});

/**
 * GET /api/v1/reports/attendance-exceptions
 * Attendance Exception Audit (delay duration, unstaffed gates, geofence breaches)
 */
router.get('/attendance-exceptions', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const access = await resolveUserAccess(req);
    const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
    const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

    if (!access.isDeveloper && access.accessibleGateIds.length === 0) {
      return res.json({
        startDateStr: (req.query.startDate as string) || getISTDateString(new Date()),
        endDateStr: (req.query.endDate as string) || getISTDateString(new Date()),
        metrics: {
          totalExceptions: 0,
          lateArrivalsCount: 0,
          extendedDutyCount: 0,
          unstaffedGateCount: 0,
          earlyDeparturesCount: 0,
          geofenceBreachCount: 0,
          offlineRejectedCount: 0,
          supervisorForceCheckoutCount: 0,
          totalDelayMinutes: 0,
          totalDelayHoursFormatted: '0m',
          safetyComplianceScore: 100,
        },
        exceptions: [],
      });
    }

    const { startDate, endDate, severity, type } = req.query;
    const filter = {
      startDate: startDate as string | undefined,
      endDate: endDate as string | undefined,
      gateId: targetGateIds.length === 1 ? targetGateIds[0] : undefined,
      gateIds: targetGateIds.length > 0 ? targetGateIds : undefined,
      severity: severity as string | undefined,
      type: type as string | undefined,
    };
    const data = await getAttendanceExceptionReportData(filter, req.user);
    res.json(data);
  } catch (error) {
    next(error);
  }
});

router.get('/export', async (req: AuthRequest, res: Response, next: any) => {
  try {
    const reportType = (req.query.reportType as string || 'complete_log').toLowerCase();
    const format = (req.query.format as string || 'xlsx').toLowerCase();
    const statusFilter = typeof req.query.status === 'string' ? req.query.status.toUpperCase() : 'ALL';
    const shiftFilter = typeof req.query.shift === 'string' ? req.query.shift.toUpperCase() : 'ALL';

    // ── REPORT TYPE: ATTENDANCE MUSTER REPORT ──
    if (reportType === 'attendance') {
      const access = await resolveUserAccess(req);
      const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
      const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

      const { startDate, endDate, userId, shiftCode, status } = req.query;
      const filter = {
        startDate: startDate as string | undefined,
        endDate: endDate as string | undefined,
        gateId: targetGateIds.length === 1 ? targetGateIds[0] : undefined,
        gateIds: targetGateIds.length > 0 ? targetGateIds : undefined,
        userId: userId ? parseInt(userId as string, 10) : undefined,
        shiftCode: shiftCode as string | undefined,
        status: status as string | undefined,
      };
      const data = await getAttendanceReportData(filter, req.user);
      const filenameBase = `Staff_Attendance_Register_${data.startDateStr}_to_${data.endDateStr}`;

      if (format === 'xlsx' || format === 'excel') {
        return await exportAttendanceExcel(res, data, { filenameBase });
      } else if (format === 'pdf') {
        return await exportAttendancePdf(res, data, { filenameBase });
      } else if (format === 'csv') {
        return exportAttendanceCsv(res, data, { filenameBase });
      } else {
        return await exportAttendanceExcel(res, data, { filenameBase });
      }
    }

    // ── REPORT TYPE: ATTENDANCE EXCEPTION AUDIT REPORT ──
    if (reportType === 'attendance_exception' || reportType === 'attendance_exceptions' || reportType === 'exception') {
      const access = await resolveUserAccess(req);
      const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
      const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

      const { startDate, endDate, severity, type } = req.query;
      const filter = {
        startDate: startDate as string | undefined,
        endDate: endDate as string | undefined,
        gateId: targetGateIds.length === 1 ? targetGateIds[0] : undefined,
        gateIds: targetGateIds.length > 0 ? targetGateIds : undefined,
        severity: severity as string | undefined,
        type: type as string | undefined,
      };
      const data = await getAttendanceExceptionReportData(filter, req.user);
      const filenameBase = `Attendance_Exception_Audit_Report_${data.startDateStr}_to_${data.endDateStr}`;

      if (format === 'xlsx' || format === 'excel') {
        return await exportAttendanceExceptionExcel(res, data, { filenameBase });
      } else if (format === 'pdf') {
        return await exportAttendanceExceptionPdf(res, data, { filenameBase });
      } else if (format === 'csv') {
        return exportAttendanceExceptionCsv(res, data, { filenameBase });
      } else {
        return await exportAttendanceExceptionExcel(res, data, { filenameBase });
      }
    }

    // ── REPORT TYPE: DEVELOPER GATE & DEVICE MAPPING ──
    if (reportType === 'device_mapping' || reportType === 'mapping') {
      if (!isDeveloperUser(req.user)) {
        return res.status(403).json({ error: 'Access denied: Gate & Device Mapping is restricted to Developer role only' });
      }

      const mappingData = await getDeviceMappingReportData();
      const dateStr = getISTDateString(new Date());
      const filenameBase = `LC_Gate_Device_IoT_Mapping_${dateStr}`;

      if (format === 'xlsx' || format === 'excel') {
        return await exportDeviceMappingExcel(res, mappingData, { filenameBase });
      } else if (format === 'pdf') {
        return await exportDeviceMappingPdf(res, mappingData, { filenameBase });
      } else {
        return exportDeviceMappingCsv(res, mappingData, { filenameBase });
      }
    }

    // ── REPORT TYPE: COUNT REPORT ──
    if (reportType === 'count') {
      const access = await resolveUserAccess(req);
      const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
      const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

      const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

      const countData = await getCountReportAnalytics({ targetGateIds, startDateStr, endDateStr });
      const filenameBase = `LC_Gate_Count_Report_${startDateStr}_to_${endDateStr}`;

      if (format === 'xlsx' || format === 'excel') {
        return await exportCountExcel(res, countData, { filenameBase });
      } else if (format === 'pdf') {
        return await exportCountPdf(res, countData, { filenameBase });
      } else {
        return exportCountCsv(res, countData, { filenameBase });
      }
    }

    // ── REPORT TYPE: HOLISTIC MANAGEMENT REPORT ──
    if (reportType === 'holistic') {
      const access = await resolveUserAccess(req);
      const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;
      const { targetGateIds } = await resolveFilteredGateIds(access, undefined, gateIdsParam);

      const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

      const holisticData = await getHolisticReportAnalytics({ targetGateIds, startDateStr, endDateStr });
      const filenameBase = `LC_Gate_Holistic_Management_Report_${startDateStr}_to_${endDateStr}`;

      if (format === 'xlsx' || format === 'excel') {
        return await exportHolisticExcel(res, holisticData, { filenameBase });
      } else if (format === 'pdf') {
        return await exportHolisticPdf(res, holisticData, { filenameBase });
      } else {
        return exportHolisticCsv(res, holisticData, { filenameBase });
      }
    }

    // ── REPORT TYPE: DURATION / CYCLE REPORT ──
    if (reportType === 'duration' || reportType === 'cycle') {
      const access = await resolveUserAccess(req);
      const scopeGroupIdsParam = (req.query.scopeGroupIds || req.query.scopeGroupId) as string | undefined;
      const gateIdsParam = (req.query.gateIds || req.query.gateId) as string | undefined;

      const { targetGateIds, targetScopeGroupIds } = await resolveFilteredGateIds(
        access,
        scopeGroupIdsParam,
        gateIdsParam
      );

      const { startDateStr, endDateStr } = resolveQueryDateRange(req.query);

      const cycleData = await getFullCycleAnalytics({
        targetGateIds,
        targetScopeGroupIds,
        startDateStr,
        endDateStr
      });

      const filenameBase = `LC_Gate_Cycle_Report_${startDateStr}_to_${endDateStr}`;

      if (format === 'xlsx' || format === 'excel') {
        return await exportCycleExcel(res, cycleData, { filenameBase });
      } else if (format === 'pdf') {
        return await exportCyclePdf(res, cycleData, { filenameBase });
      } else {
        return exportCycleCsv(res, cycleData, { filenameBase });
      }
    }

    // ── REPORT TYPE 1: COMPLETE LOG REPORT ──
    const data = await fetchFilteredOperationalEvents(req);
    const columnsParam = req.query.columns ? (req.query.columns as string).split(',').map(c => c.trim()) : null;

    const ALL_COLUMNS = [
      { key: 'scopeGroup', label: 'Station / Division' },
      { key: 'lcNumber', label: 'LC Number' },
      { key: 'masterUnit', label: 'Master Unit' },
      { key: 'locationName', label: 'Location Name' },
      { key: 'zone', label: 'Zone' },
      { key: 'division', label: 'Division' },
      { key: 'openedDate', label: 'Date' },
      { key: 'openedTime', label: 'Opened Time (IST)' },
      { key: 'closedTime', label: 'Closed Time (IST)' },
      { key: 'durationFormatted', label: 'Duration' },
      { key: 'durationSeconds', label: 'Duration (Sec)' },
      { key: 'status', label: 'Status' }
    ];

    const activeColumns = columnsParam && columnsParam.length > 0
      ? ALL_COLUMNS.filter(c => columnsParam.includes(c.key))
      : ALL_COLUMNS;

    const filenameBase = `LC_Gate_Complete_Log_${data.startDateStr}_to_${data.endDateStr}`;

    if (format === 'xlsx' || format === 'excel') {
      return await exportCompleteLogExcel(res, data as any, activeColumns, { shiftFilter, statusFilter, filenameBase });
    } else if (format === 'pdf') {
      return await exportCompleteLogPdf(res, data as any, activeColumns, { shiftFilter, statusFilter, filenameBase });
    } else {
      return exportCompleteLogCsv(res, data as any, activeColumns, { filenameBase });
    }
  } catch (error) {
    next(error);
  }
});



/**
 * 4. POST /api/v1/reports/events
 * Record a live or manual gate open/close event
 */
const recordEventSchema = z.object({
  gateId: z.number().int(),
  openedAt: z.string().datetime().optional(),
  closedAt: z.string().datetime().nullable().optional(),
  status: z.enum(['OPEN', 'CLOSED', 'EXTENDED_DELAY']).default('CLOSED'),
  openedBy: z.string().optional(),
  closedBy: z.string().nullable().optional(),
  trainNumber: z.string().optional(),
  remarks: z.string().optional()
});

router.post('/events', requireModule('reports'), requireAdmin, async (req: AuthRequest, res, next) => {
  try {
    const data = recordEventSchema.parse(req.body);

    const gate = await prisma.lCGate.findUnique({ where: { id: data.gateId } });
    if (!gate) return res.status(404).json({ error: 'LC Gate not found' });
    if (!(await ensureGateAccess(req, res, gate.id))) return;

    const openedAt = data.openedAt ? new Date(data.openedAt) : new Date();
    const closedAt = data.closedAt ? new Date(data.closedAt) : (data.status === 'CLOSED' ? new Date() : null);

    let durationSeconds: number | null = null;
    if (closedAt) {
      durationSeconds = Math.max(0, Math.round((closedAt.getTime() - openedAt.getTime()) / 1000));
    }

    const event = await prisma.$transaction(async (tx) => {
      const created = await tx.lCGateEvent.create({
        data: {
          gateId: data.gateId,
          openedAt,
          closedAt,
          durationSeconds,
          status: durationSeconds && durationSeconds > 900 ? 'EXTENDED_DELAY' : data.status,
          openedBy: data.openedBy || (req.user as any)?.fullName || 'Operator',
          closedBy: data.closedBy || (closedAt ? (req.user as any)?.fullName || 'Operator' : null),
          trainNumber: data.trainNumber,
          remarks: data.remarks
        }
      });
      await recordEventChangeInTx(tx, created, 'INSERT');
      return created;
    });

    res.status(201).json(event);
  } catch (error) {
    next(error);
  }
});

/**
 * PUT /api/v1/reports/events/:id
 * Administrative operational event correction
 */
router.put('/events/:id', requireModule('reports'), requireAdmin, async (req: AuthRequest, res, next) => {
  try {
    const id = parseInt(req.params.id, 10);
    if (isNaN(id)) return res.status(400).json({ error: 'Invalid event ID' });

    const existing = await prisma.lCGateEvent.findUnique({ where: { id } });
    if (!existing) return res.status(404).json({ error: 'Event not found' });
    if (!(await ensureGateAccess(req, res, existing.gateId))) return;

    const { status, closedAt, openedAt, remarks, trainNumber } = req.body;
    const parsedOpened = openedAt !== undefined ? new Date(openedAt) : existing.openedAt;
    if (isNaN(parsedOpened.getTime())) {
      return res.status(400).json({ error: 'Invalid openedAt timestamp' });
    }
    const parsedClosed =
      closedAt === null ? null : (closedAt !== undefined ? new Date(closedAt) : existing.closedAt);
    if (parsedClosed !== null && isNaN(parsedClosed.getTime())) {
      return res.status(400).json({ error: 'Invalid closedAt timestamp' });
    }

    const updatedEvent = await prisma.$transaction(async (tx) => {
      const newOpened = parsedOpened;
      // Bug 3.2 fix: handle explicit closedAt: null so events can be reopened
      const newClosed = parsedClosed;
      let durationSeconds: number | null = closedAt === null ? null : existing.durationSeconds;
      if (newClosed) {
        durationSeconds = Math.max(0, Math.round((newClosed.getTime() - newOpened.getTime()) / 1000));
      }

      const updated = await tx.lCGateEvent.update({
        where: { id },
        data: {
          ...(status && { status: durationSeconds && durationSeconds > 900 ? 'EXTENDED_DELAY' : status }),
          ...(openedAt && { openedAt: newOpened }),
          ...(closedAt !== undefined && { closedAt: newClosed }),
          durationSeconds,
          ...(remarks !== undefined && { remarks }),
          ...(trainNumber !== undefined && { trainNumber }),
        },
      });

      await recordEventChangeInTx(tx, updated, 'UPDATE');
      return updated;
    });

    res.json(updatedEvent);
  } catch (error) {
    next(error);
  }
});

/**
 * DELETE /api/v1/reports/events/:id
 * Single operational event deletion with tombstone logging & revision bump
 */
router.delete('/events/:id', requireModule('reports'), requireAdmin, async (req: AuthRequest, res, next) => {
  try {
    const id = parseInt(req.params.id, 10);
    if (isNaN(id)) return res.status(400).json({ error: 'Invalid event ID' });

    const existing = await prisma.lCGateEvent.findUnique({ where: { id }, select: { id: true, gateId: true } });
    if (!existing) return res.status(404).json({ error: 'Event not found' });
    if (!(await ensureGateAccess(req, res, existing.gateId))) return;

    await deleteOperationalEvent(id);
    res.status(204).send();
  } catch (error) {
    next(error);
  }
});

/**
 * POST /api/v1/reports/events/batch-delete
 * Bulk operational event deletion with tombstone logging & revision bump
 */
router.post('/events/batch-delete', requireModule('reports'), requireAdmin, async (req: AuthRequest, res, next) => {
  try {
    const { eventIds } = req.body;
    if (!Array.isArray(eventIds) || eventIds.length === 0) {
      return res.status(400).json({ error: 'eventIds array required' });
    }

    const ids = eventIds.map((id: any) => parseInt(id, 10)).filter((id: number) => !isNaN(id));
    if (ids.length === 0) {
      return res.status(400).json({ error: 'Valid eventIds array required' });
    }

    const targetEvents = await prisma.lCGateEvent.findMany({
      where: { id: { in: ids } },
      select: { gateId: true },
    });
    const distinctGateIds = Array.from(new Set(targetEvents.map((e) => e.gateId)));
    for (const gId of distinctGateIds) {
      if (!(await ensureGateAccess(req, res, gId))) return;
    }

    const deletedCount = await deleteOperationalEvents(ids);
    res.json({ message: 'Operational events deleted successfully', count: deletedCount });
  } catch (error) {
    next(error);
  }
});

/**
 * 5. POST /api/v1/reports/sync-telemetry
 * Explicitly triggers synchronizing historical telemetry transitions into LCGateEvent
 */
router.post('/sync-telemetry', requireModule('reports'), requireAdmin, async (req: AuthRequest, res, next) => {
  try {
    const result = await syncHistoricalTelemetryEvents();
    res.json({ message: 'Telemetry events synced successfully', ...result });
  } catch (error) {
    next(error);
  }
});

export default router;
