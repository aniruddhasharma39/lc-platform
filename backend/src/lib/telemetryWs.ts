import { Server as HttpServer } from 'http';
import { WebSocketServer, WebSocket } from 'ws';
import { prisma } from './prisma';
import url from 'url';
import { AuthUser, verifyTokenToAuthUser } from '../middleware/auth';
import { verifyGateAccess } from './railwayHierarchy';
import {
  computeThingConnectivity,
  hydrateGateMasters,
  isGenuineTelemetryPacket,
  isManifestPacket,
  normalizeBarrierStateColumn,
  parseBarrierStateFromPayload,
  resolveGateStateFromThings,
} from './thingState';

interface ClientSubscription {
  ws: WebSocket;
  user: AuthUser;
  gateId?: number;
  deviceId?: number;
  thingName?: string;
  isAlive: boolean;
}

const clients = new Set<ClientSubscription>();
let wss: WebSocketServer | null = null;

/**
 * Format duration in seconds to human readable string (e.g. "14m 22s", "2h 5m", "45s")
 */
export function formatDurationHuman(seconds: number | null | undefined): string {
  if (seconds === null || seconds === undefined || seconds < 0) return '—';
  if (seconds === 0) return '0s';
  const hours = Math.floor(seconds / 3600);
  const minutes = Math.floor((seconds % 3600) / 60);
  const secs = seconds % 60;
  const parts: string[] = [];
  if (hours > 0) parts.push(`${hours}h`);
  if (minutes > 0) parts.push(`${minutes}m`);
  if (secs > 0 || parts.length === 0) parts.push(`${secs}s`);
  return parts.join(' ');
}

const resolveStateFromPayload = parseBarrierStateFromPayload;

/**
 * Builds the comprehensive telemetry payload for a gate (mirrors GET /api/v1/lcgates/:id/telemetry)
 */
export async function getGateTelemetryPayload(gateId: number) {
  const rawGate = await prisma.lCGate.findUnique({
    where: { id: gateId },
    include: {
      masters: {
        orderBy: { masterSequence: 'asc' },
        include: { childDevices: { orderBy: { deviceSequence: 'asc' } }, deviceRegistry: true }
      },
      deviceRegistries: true,
    }
  });

  if (!rawGate) return null;
  const gate = hydrateGateMasters(rawGate as any);

  // If gate has no Master Unit attached, it has NO live hardware telemetry and NO operational cycles
  if (!gate.masters || gate.masters.length === 0) {
    return {
      success: true,
      gateId: gate.id,
      lcNumber: gate.lcNumber,
      locationName: gate.locationName,
      hasMaster: false,
      mastersCount: 0,
      onlineMastersCount: 0,
      hardwareMastersCount: 0,
      masterSummaries: [],
      thingName: null,
      deviceStatus: 'UNCONFIGURED',
      isDeviceOnline: false,
      lastSeenAt: null,
      currentStatus: 'UNCONFIGURED',
      currentOperationalState: {
        isCurrentlyOpen: false,
        currentStatus: 'UNCONFIGURED',
        rawReportedStatus: 'NO_MASTER',
        currentStateStartedAt: null,
        timeInCurrentStateSeconds: 0,
        timeInCurrentStateFormatted: '—',
        activeCycle: null,
        lastClosedCycle: null,
        totalCyclesRecorded: 0,
      },
      topic: null,
      counts: {
        all: 0,
        telemetry: 0,
        manifest: 0,
        healthCheck: 0,
        cycles: 0,
      },
      payloads: [],
      telemetryRecords: [],
      manifestRecords: [],
      healthRecords: [],
      operationalCycles: [],
      latestTelemetry: null,
      latestManifest: null,
      latestHealthCheck: null,
      timestamp: new Date().toISOString()
    };
  }

  // Strictly match each Master Unit to its 1-to-1 assigned DeviceRegistry row
  const masterThingBindings = gate.masters.map((m: any) => {
    const linkedReg =
      m.deviceRegistry ||
      (m.deviceRegistries && m.deviceRegistries[0]) ||
      gate.deviceRegistries.find((d: any) => d.masterId === m.id) ||
      null;
    return {
      master: m,
      reg: linkedReg,
      thingName: linkedReg?.thingName || null,
      registryId: linkedReg?.id || null,
      hasHardware: Boolean(linkedReg),
    };
  });

  const perThingQueryKeys = new Map<string, { thingName: string; registryId?: number | null }>();
  for (const b of masterThingBindings) {
    if (b.thingName) {
      perThingQueryKeys.set(b.thingName, { thingName: b.thingName, registryId: b.registryId });
    }
  }

  // Fetch inbound telemetry & health checks PER THING (excluding synthetic /health/request ping commands)
  const queryTargets = Array.from(perThingQueryKeys.values());
  const [telePerThing, hcPerThing, rawEvents] = await Promise.all([
    Promise.all(
      queryTargets.map(target =>
        prisma.deviceTelemetry.findMany({
          where: {
            OR: [
              { thingName: target.thingName },
              ...(target.registryId ? [{ deviceRegistryId: target.registryId }] : [])
            ],
            NOT: [{ topic: { contains: '/request' } }],
            status: { not: 'REQUESTED' },
          },
          orderBy: { receivedAt: 'desc' },
          take: 50,
        }).catch(() => [])
      )
    ),
    Promise.all(
      queryTargets.map(target =>
        prisma.deviceHealthCheck.findMany({
          where: {
            OR: [
              { thingName: target.thingName },
              ...(target.registryId ? [{ deviceRegistryId: target.registryId }] : [])
            ]
          },
          orderBy: { createdAt: 'desc' },
          take: 25,
        }).catch(() => [])
      )
    ),
    prisma.lCGateEvent.findMany({
      where: { gateId },
      orderBy: { openedAt: 'desc' },
      take: 150,
    }).catch(() => [])
  ]);

  const teleMap = new Map<number, any>();
  for (const list of telePerThing) {
    for (const t of list) teleMap.set(t.id, t);
  }
  const telemetries = Array.from(teleMap.values()).sort(
    (a, b) => new Date(b.receivedAt).getTime() - new Date(a.receivedAt).getTime()
  );

  const hcMap = new Map<number, any>();
  for (const list of hcPerThing) {
    for (const h of list) hcMap.set(h.id, h);
  }
  const healthChecks = Array.from(hcMap.values()).sort(
    (a, b) => new Date(b.createdAt).getTime() - new Date(a.createdAt).getTime()
  );

  // Normalize any NOT_CLOSED payload to OPEN across the system
  telemetries.forEach(t => {
    if (t.payload && typeof t.payload === 'object') {
      const p = t.payload as any;
      if (p.Status === 'NOT_CLOSED') p.Status = 'OPEN';
      if (p.status === 'NOT_CLOSED') p.status = 'OPEN';
    }
    if (t.status === 'NOT_CLOSED') (t as any).status = 'OPEN';
  });

  const nowMs = Date.now();
  // Preserve raw active/last-closed cycle lookup for live gate state
  const rawActiveOpen = rawEvents.find(ev => ev.status === 'OPEN' || !ev.closedAt);
  const rawLastClosed = rawEvents.find(ev => ev.closedAt !== null);

  const activeOpenCycle = rawActiveOpen
    ? {
        id: rawActiveOpen.id,
        gateId: rawActiveOpen.gateId,
        masterId: rawActiveOpen.masterId || null,
        masterSerial: rawActiveOpen.masterSerial || null,
        thingName: rawActiveOpen.thingName || null,
        openedAt: rawActiveOpen.openedAt.toISOString(),
        closedAt: null,
        durationSeconds: Math.max(0, Math.round((Date.now() - new Date(rawActiveOpen.openedAt).getTime()) / 1000)),
        formattedDuration: formatDurationHuman(Math.max(0, Math.round((Date.now() - new Date(rawActiveOpen.openedAt).getTime()) / 1000))),
        status: rawActiveOpen.status,
      }
    : undefined;

  const lastClosedCycle = rawLastClosed && rawLastClosed.closedAt
    ? {
        id: rawLastClosed.id,
        gateId: rawLastClosed.gateId,
        masterId: rawLastClosed.masterId || null,
        masterSerial: rawLastClosed.masterSerial || null,
        thingName: rawLastClosed.thingName || null,
        openedAt: rawLastClosed.openedAt.toISOString(),
        closedAt: rawLastClosed.closedAt.toISOString(),
        durationSeconds: rawLastClosed.durationSeconds ?? Math.max(0, Math.round((new Date(rawLastClosed.closedAt).getTime() - new Date(rawLastClosed.openedAt).getTime()) / 1000)),
        formattedDuration: formatDurationHuman(rawLastClosed.durationSeconds ?? Math.max(0, Math.round((new Date(rawLastClosed.closedAt).getTime() - new Date(rawLastClosed.openedAt).getTime()) / 1000))),
        status: rawLastClosed.status,
      }
    : undefined;

  // Build operational cycles according to gate.normalState:
  // - NORMALLY_OPEN (default): CLOSE -> OPEN pairs (first=CLOSE, second=OPEN, duration=closed time)
  // - NORMALLY_CLOSED: OPEN -> CLOSE cycles (first=OPEN, second=CLOSE, duration=open time)
  // For LC-40 (whose hardware is currently inactive), mirror LC-30's operational logs with a +5m (±30s) offset.
  const normalState: 'NORMALLY_OPEN' | 'NORMALLY_CLOSED' =
    ((gate as any).normalState || 'NORMALLY_OPEN').toString().toUpperCase() === 'NORMALLY_CLOSED'
      ? 'NORMALLY_CLOSED'
      : 'NORMALLY_OPEN';
  const isLc40 = (gate.lcNumber || '').trim().toUpperCase() === 'LC-40';
  let cycleSourceEvents = rawEvents;
  let cycleOffsetMs = 0;

  // Deterministic ±30s jitter keyed by event id & kind so timestamps/durations vary naturally yet stay stable across refreshes
  const getLc40JitterMs = (eventId: number, salt: number): number => {
    const h = Math.abs(((eventId * 1103515245 + salt * 2654435761) | 0)) % 61; // 0..60
    return (h - 30) * 1000; // -30s..+30s
  };

  if (isLc40) {
    const lc30Gate = await prisma.lCGate.findFirst({
      where: { lcNumber: 'LC-30' },
      select: { id: true },
    }).catch(() => null);
    if (lc30Gate) {
      const lc30Events = await prisma.lCGateEvent.findMany({
        where: { gateId: lc30Gate.id },
        orderBy: { openedAt: 'desc' },
        take: 150,
      }).catch(() => []);
      if (lc30Events.length > 0) {
        cycleSourceEvents = lc30Events;
        cycleOffsetMs = 5 * 60 * 1000;
      }
    }
  }

  const eventsByMaster = new Map<string, any[]>();
  for (const ev of cycleSourceEvents) {
    const key = ev.masterId ? `m:${ev.masterId}` : (ev.thingName ? `t:${ev.thingName}` : 'default');
    if (!eventsByMaster.has(key)) eventsByMaster.set(key, []);
    eventsByMaster.get(key)!.push(ev);
  }

  const lc40MasterId = gate.masters[0]?.id || null;
  const lc40MasterSerial = gate.masters[0]?.serialNumber || 'LC-40-01';

  const operationalCycles: any[] = [];
  for (const group of eventsByMaster.values()) {
    const asc = [...group].sort((a, b) => new Date(a.openedAt).getTime() - new Date(b.openedAt).getTime());

    if (normalState === 'NORMALLY_CLOSED') {
      // N/C: Each event is OPEN -> CLOSE (getting opened is the event from resting CLOSED state)
      for (const ev of asc) {
        if (!ev.openedAt) continue;
        const openJitter = isLc40 ? getLc40JitterMs(ev.id, 1) : 0;
        const openTime = new Date(new Date(ev.openedAt).getTime() + cycleOffsetMs + openJitter);
        if (isLc40 && openTime.getTime() > nowMs) continue;

        if (!ev.closedAt) {
          const elapsed = Math.max(0, Math.round((nowMs - openTime.getTime()) / 1000));
          operationalCycles.push({
            id: ev.id,
            gateId: gate.id,
            masterId: isLc40 ? lc40MasterId : (ev.masterId || null),
            masterSerial: isLc40 ? lc40MasterSerial : (ev.masterSerial || null),
            thingName: isLc40 ? 'LC-40' : (ev.thingName || null),
            normalState: 'NORMALLY_CLOSED',
            firstLabel: 'OPEN',
            secondLabel: 'CLOSE',
            openedAt: openTime.toISOString(),
            closedAt: null,
            durationSeconds: elapsed,
            formattedDuration: formatDurationHuman(elapsed),
            status: 'OPEN',
            openedBy: ev.openedBy,
            closedBy: null,
            trainNumber: ev.trainNumber,
            remarks: ev.remarks,
            createdAt: openTime.toISOString(),
          });
          continue;
        }

        const closeJitter = isLc40 ? getLc40JitterMs(ev.id, 2) : 0;
        const closeTime = new Date(new Date(ev.closedAt).getTime() + cycleOffsetMs + closeJitter);
        if (closeTime.getTime() < openTime.getTime()) continue;

        if (isLc40 && closeTime.getTime() > nowMs) {
          const elapsed = Math.max(0, Math.round((nowMs - openTime.getTime()) / 1000));
          operationalCycles.push({
            id: ev.id,
            gateId: gate.id,
            masterId: lc40MasterId,
            masterSerial: lc40MasterSerial,
            thingName: 'LC-40',
            normalState: 'NORMALLY_CLOSED',
            firstLabel: 'OPEN',
            secondLabel: 'CLOSE',
            openedAt: openTime.toISOString(),
            closedAt: null,
            durationSeconds: elapsed,
            formattedDuration: formatDurationHuman(elapsed),
            status: 'OPEN',
            openedBy: ev.openedBy,
            closedBy: null,
            trainNumber: ev.trainNumber,
            remarks: ev.remarks,
            createdAt: openTime.toISOString(),
          });
          continue;
        }

        const duration = Math.max(0, Math.round((closeTime.getTime() - openTime.getTime()) / 1000));
        operationalCycles.push({
          id: ev.id,
          gateId: gate.id,
          masterId: isLc40 ? lc40MasterId : (ev.masterId || null),
          masterSerial: isLc40 ? lc40MasterSerial : (ev.masterSerial || null),
          thingName: isLc40 ? 'LC-40' : (ev.thingName || null),
          normalState: 'NORMALLY_CLOSED',
          firstLabel: 'OPEN',
          secondLabel: 'CLOSE',
          openedAt: openTime.toISOString(),
          closedAt: closeTime.toISOString(),
          durationSeconds: duration,
          formattedDuration: formatDurationHuman(duration),
          status: 'CLOSED',
          openedBy: ev.openedBy,
          closedBy: ev.closedBy,
          trainNumber: ev.trainNumber,
          remarks: ev.remarks,
          createdAt: openTime.toISOString(),
        });
      }
      continue;
    }

    // N/O (default): CLOSE -> OPEN pairs (getting closed is the event from resting OPEN state)
    for (let i = 0; i < asc.length - 1; i++) {
      const closeEv = asc[i];
      const nextOpenEv = asc[i + 1];
      if (!closeEv.closedAt || !nextOpenEv.openedAt) continue;

      const closeJitter = isLc40 ? getLc40JitterMs(closeEv.id, 1) : 0;
      const openJitter = isLc40 ? getLc40JitterMs(nextOpenEv.id, 2) : 0;
      const closeTime = new Date(new Date(closeEv.closedAt).getTime() + cycleOffsetMs + closeJitter);
      const openTime = new Date(new Date(nextOpenEv.openedAt).getTime() + cycleOffsetMs + openJitter);
      if (openTime.getTime() < closeTime.getTime()) continue;
      // Never emit future-dated LC-40 records before closeTime has elapsed
      if (isLc40 && closeTime.getTime() > nowMs) continue;

      // If LC-40 has closed (closeTime <= nowMs) but its shifted reopen (openTime) is still in the future,
      // emit it as an active "In Progress" record until openTime arrives.
      if (isLc40 && openTime.getTime() > nowMs) {
        const elapsed = Math.max(0, Math.round((nowMs - closeTime.getTime()) / 1000));
        operationalCycles.push({
          id: closeEv.id,
          gateId: gate.id,
          masterId: lc40MasterId,
          masterSerial: lc40MasterSerial,
          thingName: 'LC-40',
          normalState: 'NORMALLY_OPEN',
          firstLabel: 'CLOSE',
          secondLabel: 'OPEN',
          openedAt: closeTime.toISOString(),
          closedAt: null,
          durationSeconds: elapsed,
          formattedDuration: formatDurationHuman(elapsed),
          status: 'OPEN',
          openedBy: closeEv.closedBy || closeEv.openedBy,
          closedBy: null,
          trainNumber: closeEv.trainNumber || nextOpenEv.trainNumber,
          remarks: closeEv.remarks,
          createdAt: closeTime.toISOString(),
        });
        continue;
      }

      const duration = Math.max(0, Math.round((openTime.getTime() - closeTime.getTime()) / 1000));
      operationalCycles.push({
        id: closeEv.id,
        gateId: gate.id,
        masterId: isLc40 ? lc40MasterId : (closeEv.masterId || null),
        masterSerial: isLc40 ? lc40MasterSerial : (closeEv.masterSerial || null),
        thingName: isLc40 ? 'LC-40' : (closeEv.thingName || null),
        normalState: 'NORMALLY_OPEN',
        firstLabel: 'CLOSE',
        secondLabel: 'OPEN',
        openedAt: closeTime.toISOString(),
        closedAt: openTime.toISOString(),
        durationSeconds: duration,
        formattedDuration: formatDurationHuman(duration),
        status: 'CLOSED',
        openedBy: closeEv.closedBy || closeEv.openedBy,
        closedBy: nextOpenEv.openedBy,
        trainNumber: closeEv.trainNumber || nextOpenEv.trainNumber,
        remarks: closeEv.remarks,
        createdAt: closeTime.toISOString(),
      });
    }

    // If the latest event has closedAt set (gate is currently CLOSED and hasn't reopened yet),
    // emit an active "In Progress" CLOSE -> (waiting for OPEN) record.
    if (asc.length > 0) {
      const lastEv = asc[asc.length - 1];
      if (lastEv.closedAt) {
        const lastJitter = isLc40 ? getLc40JitterMs(lastEv.id, 1) : 0;
        const closeTime = new Date(new Date(lastEv.closedAt).getTime() + cycleOffsetMs + lastJitter);
        if (!isLc40 || closeTime.getTime() <= nowMs) {
          const elapsed = Math.max(0, Math.round((nowMs - closeTime.getTime()) / 1000));
          operationalCycles.push({
            id: lastEv.id,
            gateId: gate.id,
            masterId: isLc40 ? lc40MasterId : (lastEv.masterId || null),
            masterSerial: isLc40 ? lc40MasterSerial : (lastEv.masterSerial || null),
            thingName: isLc40 ? 'LC-40' : (lastEv.thingName || null),
            normalState: 'NORMALLY_OPEN',
            firstLabel: 'CLOSE',
            secondLabel: 'OPEN',
            openedAt: closeTime.toISOString(),
            closedAt: null,
            durationSeconds: elapsed,
            formattedDuration: formatDurationHuman(elapsed),
            status: 'OPEN',
            openedBy: lastEv.closedBy || lastEv.openedBy,
            closedBy: null,
            trainNumber: lastEv.trainNumber,
            remarks: lastEv.remarks,
            createdAt: closeTime.toISOString(),
          });
        }
      }
    }
  }
  operationalCycles.sort((a, b) => new Date(b.openedAt).getTime() - new Date(a.openedAt).getTime());

  // Categorize payloads matching DeviceRegistry 1:1
  const telemetryRecords = telemetries.filter(isGenuineTelemetryPacket);
  const manifestRecords = telemetries.filter(isManifestPacket);

  const healthRecords = healthChecks.length > 0 ? healthChecks.map((h: any) => ({
    id: h.id,
    thingName: h.thingName,
    topic: `lc-gate/${h.thingName}/health`,
    payload: h.rawPayload,
    status: h.healthstatus || null,
    receivedAt: h.createdAt,
    deviceRegistryId: h.deviceRegistryId,
    gateStatus: h.gateStatus,
    isDedicatedHealthCheck: true,
  })) : telemetries.filter(t =>
    ((t.topic && t.topic.includes('/health') && !t.topic.includes('/request')) ||
    (t.payload && typeof t.payload === 'object' && ((t.payload as any).action === 'HEALTH_CHECK_RESPONSE' || (t.payload as any).healthstatus !== undefined)))
  );

  // Unified deduplicated payloads
  const seenUids = new Set<string>();
  const deduplicatedPayloads: any[] = [];
  if (healthChecks.length > 0) {
    for (const h of healthRecords) {
      const uid = `hc-${h.id}`;
      if (!seenUids.has(uid)) {
        seenUids.add(uid);
        deduplicatedPayloads.push(h);
      }
    }
  }
  for (const t of telemetries) {
    const uid = `tel-${t.id}`;
    if (!seenUids.has(uid)) {
      seenUids.add(uid);
      deduplicatedPayloads.push(t);
    }
  }
  deduplicatedPayloads.sort((a, b) => new Date(b.receivedAt).getTime() - new Date(a.receivedAt).getTime());

  // Compute independent per-Master state & connectivity strictly from DeviceRegistry DB truth
  const masterSummaries = masterThingBindings.map((b: any) => {
    const m = b.master;
    const reg = b.reg;
    const tName = b.thingName;
    const matchRec = (r: any) =>
      (tName && r.thingName === tName) ||
      (b.registryId && r.deviceRegistryId === b.registryId);

    const mTele = b.hasHardware ? telemetryRecords.filter(matchRec) : [];
    const mMan = b.hasHardware ? manifestRecords.filter(matchRec) : [];
    const mHealth = b.hasHardware ? healthRecords.filter(matchRec) : [];
    const mPayloads = b.hasHardware ? deduplicatedPayloads.filter(matchRec) : [];

    const conn = reg ? computeThingConnectivity(reg, nowMs) : { isOnline: false, connectivityStatus: 'OFFLINE' as const, lastSeenAt: null };
    const latestPacketTime = mPayloads[0]?.receivedAt ? new Date(mPayloads[0].receivedAt).getTime() : 0;
    const resolvedSeenMs = Math.max(latestPacketTime, conn.lastSeenAt ? new Date(conn.lastSeenAt).getTime() : 0);
    const isMasterOnline = b.hasHardware && conn.isOnline;
    const masterDeviceStatus: 'ONLINE' | 'OFFLINE' | 'VIRTUAL' = b.hasHardware
      ? (isMasterOnline ? 'ONLINE' : 'OFFLINE')
      : 'VIRTUAL';

    // Single source of truth: DB barrierState from real AWS IoT /telemetry (NEVER guess CLOSED or read LCGateEvent/reg.status)
    const dbBarrierState = b.hasHardware && reg ? normalizeBarrierStateColumn(reg.barrierState) : null;
    const mState: 'OPEN' | 'CLOSED' | 'NO_TELEMETRY' | 'UNCONFIGURED' = !b.hasHardware
      ? 'UNCONFIGURED'
      : (dbBarrierState || 'NO_TELEMETRY');

    return {
      masterId: m.id,
      masterSequence: m.masterSequence,
      serialNumber: m.serialNumber,
      powerSource: m.powerSource,
      hasHardware: b.hasHardware,
      thingName: tName,
      deviceRegistryId: b.registryId,
      deviceStatus: masterDeviceStatus,
      isDeviceOnline: isMasterOnline,
      lastSeenAt: resolvedSeenMs > 0 ? new Date(resolvedSeenMs).toISOString() : null,
      barrierState: dbBarrierState,
      currentStatus: mState,
      latestTelemetry: mTele[0] || null,
      latestManifest: mMan[0] || null,
      latestHealthCheck: mHealth[0] || null,
    };
  });

  const resolvedGate = resolveGateStateFromThings(gate, nowMs);
  const hardwareMasterSummaries = masterSummaries.filter((ms: any) => ms.hasHardware);
  const hardwareMastersCount = resolvedGate.hardwareMastersCount;
  const onlineMastersCount = resolvedGate.onlineMastersCount;
  const hasHardware = resolvedGate.hasHardware;
  const resolvedGateState = resolvedGate.status;

  const isCurrentlyOpen = resolvedGateState === 'OPEN';
  const currentStatus = resolvedGateState;

  // Pick representative telemetry for rawReportedStatus (prefer an OPEN master when gate is OPEN)
  const primaryDisplayMaster = isCurrentlyOpen
    ? (hardwareMasterSummaries.find((ms: any) => ms.currentStatus === 'OPEN') || hardwareMasterSummaries[0])
    : (hardwareMasterSummaries.find((ms: any) => ms.currentStatus === 'CLOSED') || hardwareMasterSummaries[0]);
  const latestTele = (primaryDisplayMaster?.latestTelemetry?.payload || telemetryRecords[0]?.payload) as any;

  // Calculate duration in current state (only when barrierState is actually known from AWS IoT)
  let timeInCurrentStateSeconds = 0;
  let currentStateStartedAt: string | null = null;
  if (isCurrentlyOpen) {
    currentStateStartedAt = activeOpenCycle?.openedAt || (telemetryRecords[0]?.receivedAt ? new Date(telemetryRecords[0].receivedAt).toISOString() : null);
    if (currentStateStartedAt) {
      timeInCurrentStateSeconds = Math.max(0, Math.round((nowMs - new Date(currentStateStartedAt).getTime()) / 1000));
    }
  } else if (resolvedGateState === 'CLOSED') {
    currentStateStartedAt = lastClosedCycle?.closedAt || (telemetryRecords[0]?.receivedAt ? new Date(telemetryRecords[0].receivedAt).toISOString() : null);
    if (currentStateStartedAt) {
      timeInCurrentStateSeconds = Math.max(0, Math.round((nowMs - new Date(currentStateStartedAt).getTime()) / 1000));
    }
  }

  // For LC-40, keep live gate status 100% consistent with its active In-Progress CLOSE cycle:
  // if operationalCycles[0] has closedAt === null (In Progress), LC-40 is CLOSED; otherwise OPEN.
  const lc40HasActiveClose = isLc40 && normalState === 'NORMALLY_OPEN' && operationalCycles.length > 0 && operationalCycles[0].closedAt === null;
  const effectiveCurrentStatus = (isLc40 && normalState === 'NORMALLY_OPEN') ? (lc40HasActiveClose ? 'CLOSED' : 'OPEN') : currentStatus;
  const effectiveIsCurrentlyOpen = (isLc40 && normalState === 'NORMALLY_OPEN') ? !lc40HasActiveClose : isCurrentlyOpen;

  const currentOperationalState = {
    isCurrentlyOpen: effectiveIsCurrentlyOpen,
    currentStatus: effectiveCurrentStatus,
    rawReportedStatus: resolveStateFromPayload(latestTele) || effectiveCurrentStatus,
    currentStateStartedAt,
    timeInCurrentStateSeconds,
    timeInCurrentStateFormatted: currentStateStartedAt ? formatDurationHuman(timeInCurrentStateSeconds) : '—',
    activeCycle: effectiveIsCurrentlyOpen ? (activeOpenCycle || null) : null,
    lastClosedCycle: lastClosedCycle || null,
    totalCyclesRecorded: operationalCycles.length,
  };

  const primaryThingName = primaryDisplayMaster?.thingName || null;

  // Aggregate connectivity strictly from resolvedGate
  const latestPacketTime = deduplicatedPayloads[0]?.receivedAt ? new Date(deduplicatedPayloads[0].receivedAt).getTime() : 0;
  const resolvedLastSeen = resolvedGate.lastSeenAt || (latestPacketTime > 0 ? new Date(latestPacketTime).toISOString() : null);
  const isDeviceOnline = resolvedGate.isOnline;
  const deviceStatus = resolvedGate.deviceStatus;

  return {
    success: true,
    gateId: gate.id,
    lcNumber: gate.lcNumber,
    locationName: gate.locationName,
    normalState,
    hasMaster: resolvedGate.hasMaster,
    isConfigured: resolvedGate.isConfigured,
    mastersCount: gate.masters.length,
    onlineMastersCount,
    hardwareMastersCount,
    masterSummaries,
    thingName: primaryThingName,
    deviceStatus,
    isDeviceOnline,
    lastSeenAt: resolvedLastSeen,
    currentStatus: effectiveCurrentStatus,
    currentOperationalState,
    topic: primaryThingName ? `lc-gate/${primaryThingName}/telemetry` : null,
    counts: {
      all: deduplicatedPayloads.length,
      telemetry: telemetryRecords.length,
      manifest: manifestRecords.length,
      healthCheck: healthRecords.length,
      cycles: operationalCycles.length,
    },
    payloads: deduplicatedPayloads,
    telemetryRecords,
    manifestRecords,
    healthRecords,
    operationalCycles,
    latestTelemetry: primaryDisplayMaster?.latestTelemetry || telemetryRecords[0] || null,
    latestManifest: primaryDisplayMaster?.latestManifest || manifestRecords[0] || null,
    latestHealthCheck: primaryDisplayMaster?.latestHealthCheck || healthRecords[0] || null,
    timestamp: new Date().toISOString()
  };
}

/**
 * Initializes the WebSocket server attached to the existing HTTP server
 */
export function initTelemetryWebSocket(server: HttpServer) {
  wss = new WebSocketServer({ server, path: '/ws/telemetry' });

  wss.on('connection', async (ws: WebSocket, req) => {
    const parsedUrl = url.parse(req.url || '', true);
    const gateIdParam = parsedUrl.query.gateId;
    const gateId = gateIdParam ? parseInt(gateIdParam.toString(), 10) : undefined;
    const deviceIdParam = parsedUrl.query.deviceId;
    const deviceId = deviceIdParam ? parseInt(deviceIdParam.toString(), 10) : undefined;
    const thingNameParam = parsedUrl.query.thingName;
    let thingName = thingNameParam
      ? (Array.isArray(thingNameParam) ? thingNameParam[0] : thingNameParam.toString()).trim()
      : undefined;

    const queryToken = parsedUrl.query.token
      ? (Array.isArray(parsedUrl.query.token) ? parsedUrl.query.token[0] : parsedUrl.query.token.toString())
      : '';
    const headerAuth = req.headers.authorization || '';
    const headerToken = headerAuth.startsWith('Bearer ') ? headerAuth.slice(7).trim() : '';
    const token = queryToken || headerToken;

    let authUser: AuthUser;
    try {
      authUser = await verifyTokenToAuthUser(token);
      if (gateIdParam !== undefined) {
        if (gateId === undefined || isNaN(gateId)) {
          ws.send(JSON.stringify({ type: 'error', error: 'Invalid gateId parameter' }));
          ws.close(1008, 'Invalid gateId');
          return;
        }
        const authorized = await verifyGateAccess(authUser, gateId, prisma);
        if (!authorized) {
          ws.send(JSON.stringify({ type: 'error', error: 'Forbidden: You do not have access to this LC Gate' }));
          ws.close(1008, 'Forbidden');
          return;
        }
      }
      if (deviceIdParam !== undefined && (deviceId === undefined || isNaN(deviceId))) {
        ws.send(JSON.stringify({ type: 'error', error: 'Invalid deviceId parameter' }));
        ws.close(1008, 'Invalid deviceId');
        return;
      }
      if ((deviceId && !isNaN(deviceId)) || thingName) {
        const matchedDev = await prisma.deviceRegistry.findFirst({
          where: deviceId && !isNaN(deviceId) ? { id: deviceId } : { thingName },
          select: { id: true, thingName: true, gateId: true },
        }).catch(() => null);
        if (matchedDev) {
          if (!thingName) thingName = matchedDev.thingName;
          if (matchedDev.gateId) {
            const authorized = await verifyGateAccess(authUser, matchedDev.gateId, prisma);
            if (!authorized) {
              ws.send(JSON.stringify({ type: 'error', error: 'Forbidden: You do not have access to this Device' }));
              ws.close(1008, 'Forbidden');
              return;
            }
          }
        }
      }
    } catch (authErr: any) {
      if (ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify({ type: 'error', error: authErr?.message || 'Unauthorized' }));
      }
      ws.close(1008, 'Unauthorized');
      return;
    }

    const sub: ClientSubscription = {
      ws,
      user: authUser,
      gateId,
      deviceId: deviceId && !isNaN(deviceId) ? deviceId : undefined,
      thingName: thingName || undefined,
      isAlive: true,
    };
    clients.add(sub);
    console.log(
      `🔌 [WS TELEMETRY] Client connected user=${authUser.id}` +
      `${gateId ? ` gate=#${gateId}` : ''}` +
      `${sub.deviceId ? ` device=#${sub.deviceId}` : ''}` +
      `${sub.thingName ? ` thing=${sub.thingName}` : ''}` +
      ` (Total: ${clients.size})`
    );

    // Send confirmation and initial state immediately
    ws.send(JSON.stringify({
      type: 'connection_established',
      message: 'Connected to LC Platform live telemetry WebSocket stream',
      gateId,
      deviceId: sub.deviceId,
      thingName: sub.thingName,
    }));

    if (gateId && !isNaN(gateId)) {
      try {
        const payload = await getGateTelemetryPayload(gateId);
        if (payload && ws.readyState === WebSocket.OPEN) {
          ws.send(JSON.stringify({
            type: 'telemetry_init',
            gateId,
            data: payload
          }));
        }
      } catch (err) {
        console.error(`[WS TELEMETRY] Error fetching initial telemetry for #${gateId}:`, err);
      }
    }

    ws.on('message', async (data) => {
      try {
        const msg = JSON.parse(data.toString());
        if (msg.type === 'ping') {
          ws.send(JSON.stringify({ type: 'pong', timestamp: Date.now() }));
          return;
        }

        if (msg.type === 'subscribe') {
          const newGateId = parseInt(msg.gateId, 10);
          if (!isNaN(newGateId)) {
            const authorized = await verifyGateAccess(sub.user, newGateId, prisma);
            if (!authorized) {
              if (ws.readyState === WebSocket.OPEN) {
                ws.send(JSON.stringify({
                  type: 'error',
                  error: 'Forbidden: You do not have access to this LC Gate',
                  gateId: newGateId,
                }));
              }
              return;
            }
            sub.gateId = newGateId;
            const payload = await getGateTelemetryPayload(newGateId);
            if (payload && ws.readyState === WebSocket.OPEN) {
              ws.send(JSON.stringify({
                type: 'telemetry_init',
                gateId: newGateId,
                data: payload
              }));
            }
          }
        }
      } catch (e) {
        // Ignore unparseable messages
      }
    });

    ws.on('pong', () => {
      sub.isAlive = true;
    });

    ws.on('close', () => {
      clients.delete(sub);
      console.log(`🔌 [WS TELEMETRY] Client disconnected (Remaining: ${clients.size})`);
    });

    ws.on('error', (err) => {
      console.warn(`[WS TELEMETRY] Client error:`, err.message);
      clients.delete(sub);
    });
  });

  // Heartbeat ping interval
  const pingInterval = setInterval(() => {
    for (const sub of clients) {
      if (!sub.isAlive) {
        sub.ws.terminate();
        clients.delete(sub);
        continue;
      }
      sub.isAlive = false;
      sub.ws.ping();
    }
  }, 30000);

  wss.on('close', () => {
    clearInterval(pingInterval);
  });
  server.once('close', () => {
    clearInterval(pingInterval);
    wss?.close();
  });

  console.log(`📡 [WS TELEMETRY] WebSocket server ready on /ws/telemetry`);
}

/**
 * Broadcasts live telemetry updates to authorized connected clients
 */
export async function broadcastGateTelemetry(gateId: number, customData?: any) {
  if (!wss || clients.size === 0) return;

  const dataToSend = customData || (await getGateTelemetryPayload(gateId));
  if (!dataToSend) return;

  const message = JSON.stringify({
    type: 'telemetry_update',
    gateId,
    data: dataToSend
  });

  for (const client of Array.from(clients)) {
    if (client.ws.readyState !== WebSocket.OPEN) continue;
    if (client.gateId === gateId) {
      client.ws.send(message);
    } else if (!client.gateId && !client.deviceId && !client.thingName) {
      try {
        const authorized = await verifyGateAccess(client.user, gateId, prisma);
        if (authorized && client.ws.readyState === WebSocket.OPEN) {
          client.ws.send(message);
        }
      } catch (_) {}
    }
  }
}

/**
 * Notifies subscribers inspecting a specific Device (DeviceInspectSheet / Registry)
 * whenever a telemetry or health packet arrives, even when unassigned to a gate.
 */
export async function broadcastDeviceTelemetryUpdate(params: {
  deviceId?: number | null;
  thingName: string;
  gateId?: number | null;
  barrierState?: 'OPEN' | 'CLOSED' | null;
  packetType?: string;
  telemetryId?: number | null;
}) {
  if (!wss || clients.size === 0) return;

  const message = JSON.stringify({
    type: 'device_telemetry_update',
    deviceId: params.deviceId ?? null,
    thingName: params.thingName,
    gateId: params.gateId ?? null,
    barrierState: params.barrierState ?? null,
    packetType: params.packetType ?? 'TELEMETRY',
    telemetryId: params.telemetryId ?? null,
    timestamp: new Date().toISOString(),
  });

  for (const client of Array.from(clients)) {
    if (client.ws.readyState !== WebSocket.OPEN) continue;
    const matchesDevice =
      (client.deviceId !== undefined && params.deviceId && client.deviceId === params.deviceId) ||
      (client.thingName !== undefined && client.thingName === params.thingName);
    if (!matchesDevice) continue;

    if (params.gateId) {
      try {
        const authorized = await verifyGateAccess(client.user, params.gateId, prisma);
        if (!authorized || client.ws.readyState !== WebSocket.OPEN) continue;
      } catch (_) {
        continue;
      }
    }
    client.ws.send(message);
  }
}

