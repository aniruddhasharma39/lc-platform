import { prisma } from './prisma';
import { checkAndDispatchGateStateAlert, setGatePendingCloseWindow } from './gateAlertSms';
import { broadcastDeviceTelemetryUpdate, broadcastGateTelemetry } from './telemetryWs';
import { bumpReportRevisionInTx, recordEventChangeInTx } from './reportRevisionManager';
import { bumpDirectoryRevision } from './revisionManager';
import { clusterCacheManager } from './clusterCacheManager';
import {
  GATE_ONLINE_CUTOFF_MS,
  isGenuineTelemetryPacket,
  normalizeBarrierStateColumn,
  parseBarrierStateFromPayload,
  resolveBarrierSensorComparison,
} from './thingState';

const TELEMETRY_CURSOR_SETTING_KEY = 'TELEMETRY_MONITOR_LAST_ID';
export const MIN_VALID_CYCLE_SECONDS = 90;   // 1.5-minute (90s) minimum valid operational gate cycle
export const FLICKER_MERGE_GAP_SECONDS = 30; // Brief <= 30s CLOSED dips merge back into ongoing OPEN cycle
let lastProcessedId = 0;
const lastKnownState = new Map<string, 'OPEN' | 'CLOSED'>();
const pendingCloseTimers = new Map<string, { timer: NodeJS.Timeout; closedAt: Date }>();
let isPolling = false;

export const parseGateStateFromPayload = parseBarrierStateFromPayload;

/**
 * Allows synchronous HTTP ingestion (POST /devices/telemetry) to keep the in-memory
 * state cache aligned and avoid duplicate alert/transition processing in pollTelemetryTransitions.
 */
export function markTelemetryProcessed(
  thingName: string,
  state?: 'OPEN' | 'CLOSED' | null,
  telemetryId?: number | null
) {
  if (thingName && state) {
    lastKnownState.set(thingName, state);
  }
  if (telemetryId && telemetryId > lastProcessedId) {
    lastProcessedId = telemetryId;
    persistLastProcessedId(telemetryId).catch(() => {});
  }
}

async function persistLastProcessedId(id: number): Promise<void> {
  await prisma.appSetting.upsert({
    where: { key: TELEMETRY_CURSOR_SETTING_KEY },
    create: { key: TELEMETRY_CURSOR_SETTING_KEY, value: String(id) },
    update: { value: String(id) },
  });
}

/**
 * Records an operational gate event in LCGateEvent for the Reports section
 * when a physical or simulated telemetry transition occurs.
 */
export async function recordGateTelemetryTransition(params: {
  gateId?: number | null;
  masterId?: number | null;
  masterSerial?: string | null;
  thingName: string;
  newState: 'OPEN' | 'CLOSED';
  timestamp?: Date;
}) {
  try {
    const { gateId, thingName, newState } = params;
    const timestamp = params.timestamp || new Date();

    // 1. Resolve gate ID and master unit identity strictly from explicit assignment
    let targetGateId = gateId ?? null;
    let targetMasterId: number | null = params.masterId ?? null;
    let targetMasterSerial: string | null = params.masterSerial ?? null;

    if (!targetGateId || !targetMasterId || !targetMasterSerial) {
      const foundDev = await prisma.deviceRegistry.findUnique({
        where: { thingName },
        select: {
          id: true,
          gateId: true,
          masterId: true,
          master: { select: { id: true, serialNumber: true } },
        }
      });
      if (!targetGateId && foundDev?.gateId) {
        targetGateId = foundDev.gateId;
      }
      if (!targetMasterId && foundDev?.masterId) {
        targetMasterId = foundDev.masterId;
      }
      if (!targetMasterSerial && foundDev?.master?.serialNumber) {
        targetMasterSerial = foundDev.master.serialNumber;
      }
    }

    if (!targetGateId) {
      // Hardware device is unassigned or virtual. Do not record events for any gate.
      return null;
    }

    // Scope active open cycle matching by exact masterId (or null for gate-level) so multiple masters never collide
    const masterWhere = targetMasterId ? { masterId: targetMasterId } : { masterId: null };
    const debounceKey = `${targetGateId}_${targetMasterId ?? 'gate'}`;

    if (newState === 'OPEN') {
      // Cancel any pending 30s CLOSED confirmation if sensor bounced back OPEN within 30s
      const pending = pendingCloseTimers.get(debounceKey);
      if (pending) {
        clearTimeout(pending.timer);
        pendingCloseTimers.delete(debounceKey);
        setGatePendingCloseWindow(debounceKey, targetGateId, null);
        console.log(`🔄 [REPORTS] Cancelled pending close for Gate #${targetGateId} (${thingName}) — bounced back OPEN within ${FLICKER_MERGE_GAP_SECONDS}s`);
      }

      // Check if this specific Master Unit already has an open event that hasn't closed yet
      const existingOpen = await prisma.lCGateEvent.findFirst({
        where: {
          gateId: targetGateId,
          ...masterWhere,
          status: 'OPEN',
          closedAt: null
        },
        orderBy: { openedAt: 'desc' }
      });

      if (!existingOpen) {
        // Flicker-merge: if the gate briefly dipped CLOSED <= 30s ago and returned OPEN, resume the same event
        const mergeCutoff = new Date(timestamp.getTime() - FLICKER_MERGE_GAP_SECONDS * 1000);
        const recentClosed = await prisma.lCGateEvent.findFirst({
          where: {
            gateId: targetGateId,
            ...masterWhere,
            closedAt: { gte: mergeCutoff, lte: timestamp },
            status: { in: ['CLOSED', 'EXTENDED_DELAY'] },
          },
          orderBy: { closedAt: 'desc' },
        });

        if (recentClosed) {
          return await prisma.$transaction(async (tx) => {
            const reopened = await tx.lCGateEvent.update({
              where: { id: recentClosed.id },
              data: {
                closedAt: null,
                durationSeconds: null,
                status: 'OPEN',
                closedBy: null,
              },
            });
            await recordEventChangeInTx(tx, reopened, 'UPDATE');
            console.log(`🔄 [REPORTS] Merged <=${FLICKER_MERGE_GAP_SECONDS}s dip back into OPEN event #${reopened.id} for Gate #${targetGateId}`);
            return reopened;
          });
        }

        return await prisma.$transaction(async (tx) => {
          const newEvent = await tx.lCGateEvent.create({
            data: {
              gateId: targetGateId!,
              masterId: targetMasterId,
              masterSerial: targetMasterSerial,
              thingName,
              openedAt: timestamp,
              status: 'OPEN',
              openedBy: 'Automated',
              remarks: targetMasterSerial
                ? `State transition: OPEN (${targetMasterSerial})`
                : `State transition: OPEN detected by IoT Telemetry`
            }
          });
          await recordEventChangeInTx(tx, newEvent, 'INSERT');
          console.log(`📊 [REPORTS] Logged OPEN event #${newEvent.id} for Gate #${targetGateId} / Master ${targetMasterSerial || thingName}`);
          return newEvent;
        });
      }
      return existingOpen;
    } else if (newState === 'CLOSED') {
      // Find latest OPEN event strictly for this specific Master Unit on this gate
      const openEvent = await prisma.lCGateEvent.findFirst({
        where: {
          gateId: targetGateId,
          ...masterWhere,
          status: 'OPEN',
          closedAt: null
        },
        orderBy: { openedAt: 'desc' }
      });

      if (openEvent) {
        // Already debouncing this close? Keep the original closedAt timestamp and don't reset timer
        if (pendingCloseTimers.has(debounceKey)) {
          return openEvent;
        }

        const closeTimestamp = timestamp;
        console.log(`⏳ [REPORTS] Holding CLOSED transition for Gate #${targetGateId} (${thingName}, Event #${openEvent.id}) for ${FLICKER_MERGE_GAP_SECONDS}s to suppress sensor chatter...`);

        const timer = setTimeout(async () => {
          pendingCloseTimers.delete(debounceKey);
          try {
            const currentOpen = await prisma.lCGateEvent.findUnique({ where: { id: openEvent.id } });
            if (!currentOpen || currentOpen.status !== 'OPEN' || currentOpen.closedAt !== null) {
              return;
            }
            const durationSeconds = Math.max(0, Math.round((closeTimestamp.getTime() - currentOpen.openedAt.getTime()) / 1000));
            const finalStatus = durationSeconds > 900 ? 'EXTENDED_DELAY' : 'CLOSED';

            await prisma.$transaction(async (tx) => {
              const updated = await tx.lCGateEvent.update({
                where: { id: currentOpen.id },
                data: {
                  closedAt: closeTimestamp,
                  durationSeconds,
                  status: finalStatus,
                  closedBy: 'Automated',
                  masterId: currentOpen.masterId ?? targetMasterId,
                  masterSerial: currentOpen.masterSerial ?? targetMasterSerial,
                  thingName: currentOpen.thingName ?? thingName,
                  remarks: currentOpen.remarks ? `${currentOpen.remarks} | Closed via IoT Telemetry` : `Closed via IoT Telemetry`
                }
              });
              await recordEventChangeInTx(tx, updated, 'UPDATE');
              console.log(`📊 [REPORTS] Confirmed CLOSED event #${updated.id} for Gate #${targetGateId} / Master ${targetMasterSerial || thingName}, duration: ${durationSeconds}s`);
            });

            await prisma.deviceRegistry.updateMany({
              where: { thingName },
              data: { barrierState: 'CLOSED' },
            }).catch(() => {});

            if (targetGateId) {
              broadcastGateTelemetry(targetGateId).catch(console.warn);
            }
          } catch (err: any) {
            console.error(`❌ [REPORTS] Error committing confirmed CLOSED for Gate #${targetGateId}:`, err?.message || err);
          } finally {
            setGatePendingCloseWindow(debounceKey, targetGateId, null);
          }
        }, FLICKER_MERGE_GAP_SECONDS * 1000);

        pendingCloseTimers.set(debounceKey, { timer, closedAt: closeTimestamp });
        setGatePendingCloseWindow(debounceKey, targetGateId, closeTimestamp, FLICKER_MERGE_GAP_SECONDS * 1000);
        return openEvent;
      } else {
        // First telemetry state seen on boot/cold-start is CLOSED with no prior OPEN cycle:
        // do NOT fabricate a synthetic 180s cycle; wait for a real OPEN -> CLOSED transition.
        return null;
      }
    }
  } catch (err: any) {
    console.error('Error recording gate telemetry event for reports:', err?.message || err);
    return null;
  }
}

/**
 * Backfills / synchronizes historical telemetry events into LCGateEvent
 * so all past OPEN/CLOSED operations are available in the Reports section.
 */
export async function syncHistoricalTelemetryEvents(specificGateId?: number) {
  try {
    const existingEventsCount = await prisma.lCGateEvent.count(
      specificGateId ? { where: { gateId: specificGateId } } : undefined
    );

    // 1. Fetch devices with their linked gate and master unit
    const devices = await prisma.deviceRegistry.findMany({
      where: specificGateId ? { gateId: specificGateId } : { gateId: { not: null } },
      select: {
        id: true,
        thingName: true,
        gateId: true,
        masterId: true,
        master: { select: { id: true, serialNumber: true } },
      }
    });

    if (devices.length === 0) {
      return { synced: 0, existing: existingEventsCount };
    }

    let totalSynced = 0;

    for (const dev of devices) {
      if (!dev.gateId) continue;

      // Skip backfill for this specific device/master if it already has events (unless gate explicitly requested)
      if (!specificGateId) {
        const masterEventCount = await prisma.lCGateEvent.count({
          where: {
            gateId: dev.gateId,
            ...(dev.masterId ? { masterId: dev.masterId } : { thingName: dev.thingName })
          }
        });
        if (masterEventCount > 0) continue;
      }

      const masterSerial = dev.master?.serialNumber || null;

      const rawRecords = await prisma.deviceTelemetry.findMany({
        where: {
          OR: [
            { thingName: dev.thingName },
            { deviceRegistryId: dev.id },
          ],
          topic: { contains: '/telemetry' },
        },
        orderBy: { receivedAt: 'asc' }
      });

      const records = rawRecords.filter(isGenuineTelemetryPacket);
      if (records.length === 0) continue;

      let prevState: 'OPEN' | 'CLOSED' | null = null;
      let currentOpenEventId: number | null = null;
      let openTimestamp: Date | null = null;

      for (const r of records) {
        const state = parseGateStateFromPayload(r.payload);
        if (!state) continue;

        if (state !== prevState) {
          const timestamp = new Date(r.receivedAt);

          if (state === 'OPEN') {
            await prisma.$transaction(async (tx) => {
              const ev = await tx.lCGateEvent.create({
                data: {
                  gateId: dev.gateId!,
                  masterId: dev.masterId,
                  masterSerial,
                  thingName: dev.thingName,
                  openedAt: timestamp,
                  status: 'OPEN',
                  openedBy: 'Automated',
                  remarks: masterSerial
                    ? `State transition: OPEN (${masterSerial})`
                    : `State transition: OPEN detected by IoT Telemetry`
                }
              });
              await recordEventChangeInTx(tx, ev, 'INSERT');
              currentOpenEventId = ev.id;
            });
            openTimestamp = timestamp;
            totalSynced++;
          } else if (state === 'CLOSED') {
            if (currentOpenEventId && openTimestamp) {
              const durationSeconds = Math.max(0, Math.round((timestamp.getTime() - openTimestamp.getTime()) / 1000));
              const finalStatus = durationSeconds > 900 ? 'EXTENDED_DELAY' : 'CLOSED';

              await prisma.$transaction(async (tx) => {
                const updated = await tx.lCGateEvent.update({
                  where: { id: currentOpenEventId! },
                  data: {
                    closedAt: timestamp,
                    durationSeconds,
                    status: finalStatus,
                    closedBy: 'Automated',
                    remarks: masterSerial
                      ? `State transition: CLOSED (${masterSerial})`
                      : `State transition: CLOSED detected by IoT Telemetry`
                  }
                });
                await recordEventChangeInTx(tx, updated, 'UPDATE');
              });
              currentOpenEventId = null;
              openTimestamp = null;
            }
            // Do not synthesize fake 180s cycles if history began in CLOSED state
          }
          prevState = state;
        }
      }
    }

    console.log(`📊 [REPORTS SYNC] Successfully synced ${totalSynced} operational events from historical telemetry stream.`);
    return { synced: totalSynced, existing: existingEventsCount };
  } catch (err: any) {
    console.error('Error syncing historical telemetry events:', err?.message || err);
    return { synced: 0, error: err?.message };
  }
}

/**
 * Initializes the monitor by restoring persisted watermark or seeding current state
 */
export async function initTelemetryMonitor() {
  try {
    const [savedCursor, latestTele] = await Promise.all([
      prisma.appSetting.findUnique({
        where: { key: TELEMETRY_CURSOR_SETTING_KEY },
        select: { value: true }
      }),
      prisma.deviceTelemetry.findFirst({
        orderBy: { id: 'desc' },
        select: { id: true }
      }),
    ]);

    const parsedSavedId = savedCursor?.value ? parseInt(savedCursor.value, 10) : NaN;
    const hasSavedCursor = !isNaN(parsedSavedId) && parsedSavedId >= 0;

    if (hasSavedCursor) {
      // Guard against DB restore/reset where max telemetry ID is lower than saved watermark
      lastProcessedId = latestTele ? Math.min(parsedSavedId, latestTele.id) : 0;
    } else if (latestTele) {
      lastProcessedId = latestTele.id;
    }

    // Seed latest known states strictly from DeviceRegistry.barrierState (populated from genuine /telemetry)
    const devices = await prisma.deviceRegistry.findMany({
      select: { id: true, thingName: true, barrierState: true }
    });

    for (const d of devices) {
      const dbState = normalizeBarrierStateColumn(d.barrierState);
      if (dbState) {
        lastKnownState.set(d.thingName, dbState);
      } else {
        const lastTele = await prisma.deviceTelemetry.findFirst({
          where: {
            OR: [
              { deviceRegistryId: d.id },
              { thingName: d.thingName }
            ],
            topic: { contains: '/telemetry' },
            NOT: [
              { topic: { contains: '/health' } },
              { topic: { contains: '/request' } }
            ],
          },
          orderBy: { receivedAt: 'desc' }
        });

        if (lastTele && isGenuineTelemetryPacket(lastTele)) {
          const state = parseGateStateFromPayload(lastTele.payload);
          if (state) {
            lastKnownState.set(d.thingName, state);
          }
        }
      }
    }

    if (!hasSavedCursor) {
      // Initial backfill only when bootstrapping without an existing watermark
      await syncHistoricalTelemetryEvents();
      await persistLastProcessedId(lastProcessedId).catch(() => {});
    }

    console.log(`📡 [TELEMETRY MONITOR] Initialized at telemetry ID ${lastProcessedId}. Tracking ${lastKnownState.size} device states.`);
  } catch (err: any) {
    console.error('Failed to initialize telemetry monitor:', err?.message || err);
  }
}

/**
 * Checks for new telemetry entries inserted by AWS Lambda or API and detects state transitions
 */
export async function pollTelemetryTransitions() {
  if (isPolling) return;
  isPolling = true;

  const BATCH_SIZE = 200;
  const MAX_BATCHES_PER_TICK = 5;

  try {
    const startCursor = lastProcessedId;

    for (let batch = 0; batch < MAX_BATCHES_PER_TICK; batch++) {
      const newRecords = await prisma.deviceTelemetry.findMany({
        where: { id: { gt: lastProcessedId } },
        orderBy: { id: 'asc' },
        take: BATCH_SIZE,
      });

      if (newRecords.length === 0) break;

      for (const record of newRecords) {
        lastProcessedId = Math.max(lastProcessedId, record.id);

        const thingName = record.thingName;
        if (!thingName) continue;

        if (!isGenuineTelemetryPacket(record)) continue;

        const currentState = parseGateStateFromPayload(record.payload);
        if (!currentState) continue;

        // Read DeviceRegistry BEFORE mutating so persisted barrierState is never clobbered prior to transition check
        const device = await prisma.deviceRegistry.findUnique({
          where: { thingName },
          include: {
            master: { select: { id: true, serialNumber: true } }
          }
        });

        // Skip duplicate work if synchronous POST /devices/telemetry already processed this exact row ID
        if (device && device.lastTelemetryId && device.lastTelemetryId >= record.id) {
          lastKnownState.set(thingName, currentState);
          continue;
        }

        const packetTime = record.receivedAt ? new Date(record.receivedAt) : new Date();
        const existingTeleAt = device?.lastTelemetryAt ? new Date(device.lastTelemetryAt) : null;

        // Ignore stale out-of-order packets so historical retries cannot regress live barrierState
        if (existingTeleAt && packetTime.getTime() < existingTeleAt.getTime()) {
          continue;
        }

        const persistedPrevState = normalizeBarrierStateColumn(device?.barrierState);
        const prevState = lastKnownState.get(thingName) ?? persistedPrevState;

        if (device) {
          const currentSeenMs = device.lastSeenAt ? new Date(device.lastSeenAt).getTime() : 0;
          const nextSeenAt = packetTime.getTime() > currentSeenMs ? packetTime : (device.lastSeenAt || packetTime);
          const debounceKey = device.gateId ? `${device.gateId}_${device.masterId ?? 'gate'}` : '';
          const keepOpenWhileConfirmingClose =
            currentState === 'CLOSED' &&
            debounceKey !== '' &&
            (pendingCloseTimers.has(debounceKey) ||
              (prevState === 'OPEN' && normalizeBarrierStateColumn(device.barrierState) === 'OPEN'));
          await prisma.deviceRegistry.update({
            where: { id: device.id },
            data: {
              connectivityStatus: 'ONLINE',
              lastSeenAt: nextSeenAt,
              ...(keepOpenWhileConfirmingClose ? {} : { barrierState: currentState }),
              lastTelemetryAt: packetTime,
              lastTelemetryId: record.id,
            },
          }).catch(() => {});
        }

        // Update in-memory tracker immediately after DB write
        lastKnownState.set(thingName, currentState);

        // Transition detected! (e.g., OPEN ➔ CLOSED or CLOSED ➔ OPEN)
        if (prevState !== currentState) {
          const cmp = resolveBarrierSensorComparison(record.payload);
          const sourceNote = cmp.mismatch
            ? ` [LimitSwitch=${cmp.limitSwitchState} overrode Status=${cmp.statusState}]`
            : ` [Source=${cmp.source}]`;
          console.log(`⚡ [TELEMETRY MONITOR] State transition detected for "${thingName}": ${prevState || 'INITIAL'} ➔ ${currentState}${sourceNote}`);

          // Commit operational event for Reports BEFORE broadcasting WS telemetry & dispatching alerts
          const recordedEvent = await recordGateTelemetryTransition({
            gateId: device?.gateId,
            masterId: device?.masterId,
            masterSerial: device?.master?.serialNumber || null,
            thingName,
            newState: currentState,
            timestamp: packetTime,
          }).catch(err => {
            console.error('Error recording telemetry event for reports:', err);
            return null;
          });

          if (prevState && currentState === 'OPEN') {
            // Trigger SMS/Push alert asynchronously only when gate transitions to OPEN (deduplicated by eventId)
            checkAndDispatchGateStateAlert({
              deviceId: device?.id,
              gateId: device?.gateId,
              masterId: device?.masterId,
              masterSerial: device?.master?.serialNumber || null,
              thingName,
              serialNumber: device?.serialNumber || thingName,
              newState: currentState,
              timestamp: recordedEvent?.openedAt ? new Date(recordedEvent.openedAt) : packetTime,
              eventId: recordedEvent?.id ?? null,
            }).catch(err => console.error('Error dispatching alert from telemetry monitor:', err));
          }

          if (device?.gateId) {
            broadcastGateTelemetry(device.gateId).catch(console.warn);
          }
        } else if (device?.gateId) {
          broadcastGateTelemetry(device.gateId).catch(console.warn);
        }

        // Notify any device-level inspector subscribers (assigned or unassigned) immediately
        broadcastDeviceTelemetryUpdate({
          deviceId: device?.id,
          thingName,
          gateId: device?.gateId,
          barrierState: currentState,
          packetType: 'TELEMETRY',
          telemetryId: record.id,
        }).catch(console.warn);
      }

      if (newRecords.length < BATCH_SIZE) break;
    }

    if (lastProcessedId > startCursor) {
      await persistLastProcessedId(lastProcessedId).catch(() => {});
    }

    // Purge any closed bounce/chatter cycles shorter than 60s once 30s merge window has passed
    await purgeShortBounceEvents().catch((err) =>
      console.error('Error purging short bounce events:', err?.message || err)
    );
  } catch (err: any) {
    console.error('Error in pollTelemetryTransitions:', err?.message || err);
  } finally {
    isPolling = false;
  }
}

/**
 * Universal 60s Minimum Cycle Rule:
 * Deletes automated closed events < MIN_VALID_CYCLE_SECONDS (60s) once FLICKER_MERGE_GAP_SECONDS (30s)
 * has elapsed without re-opening, writing tombstones + DELETE changelog for full sync integrity.
 */
export async function purgeShortBounceEvents(minSeconds = MIN_VALID_CYCLE_SECONDS, graceSeconds = FLICKER_MERGE_GAP_SECONDS) {
  const closedCutoff = new Date(Date.now() - graceSeconds * 1000);
  const candidates = await prisma.lCGateEvent.findMany({
    where: {
      status: 'CLOSED',
      durationSeconds: { not: null, lt: minSeconds },
      closedAt: { not: null, lt: closedCutoff },
    },
    take: 200,
  });

  if (candidates.length === 0) return 0;

  const affectedGates = Array.from(new Set(candidates.map((c) => c.gateId)));

  await prisma.$transaction(async (tx) => {
    await tx.lCGateEventTombstone.createMany({
      data: candidates.map((ev) => ({
        eventId: ev.id,
        gateId: ev.gateId,
        openedAt: ev.openedAt,
      })),
    });

    for (const ev of candidates) {
      await recordEventChangeInTx(tx, ev, 'DELETE');
    }

    await tx.lCGateEvent.deleteMany({
      where: { id: { in: candidates.map((c) => c.id) } },
    });
  });

  for (const gid of affectedGates) {
    broadcastGateTelemetry(gid).catch(() => {});
  }

  console.log(`🧹 [REPORTS] Purged ${candidates.length} short sensor-bounce event(s) (<${minSeconds}s) across ${affectedGates.length} gate(s).`);
  return candidates.length;
}

/**
 * 65-Minute Rule: Periodic Heartbeat is 1 hour (3600s) + 5 min network grace period.
 * If no message received for > 65 minutes, background worker marks device status = "OFFLINE".
 */
export async function checkAndMarkOfflineDevices() {
  const cutoffDate = new Date(Date.now() - GATE_ONLINE_CUTOFF_MS);

  try {
    const candidates = await prisma.deviceRegistry.findMany({
      where: {
        connectivityStatus: 'ONLINE',
        OR: [
          { lastSeenAt: { lt: cutoffDate } },
          { lastSeenAt: null }
        ]
      },
      select: {
        id: true,
        thingName: true,
        lastSeenAt: true,
        gate: { select: { lcNumber: true, locationName: true, zone: true, division: true } },
        master: { select: { serialNumber: true } },
      }
    });

    if (candidates.length === 0) return;

    const result = await prisma.deviceRegistry.updateMany({
      where: {
        id: { in: candidates.map((d) => d.id) },
        connectivityStatus: 'ONLINE',
      },
      data: {
        connectivityStatus: 'OFFLINE'
      }
    });

    if (result.count > 0) {
      console.log(`📡 [DEVICE STATUS WORKER] Marked ${result.count} devices as connectivityStatus=OFFLINE (no packet for > 65 minutes).`);
      await bumpDirectoryRevision([], true);
      clusterCacheManager.clear();
    }
  } catch (err: any) {
    console.error('[DEVICE STATUS WORKER ERROR] Failed to sweep offline devices:', err?.message || err);
  }
}

/**
 * Starts the continuous telemetry poller and 65-minute offline status worker
 */
export function startTelemetryMonitor(intervalMs = 3000) {
  initTelemetryMonitor().then(() => {
    pollTelemetryTransitions();
    setInterval(pollTelemetryTransitions, intervalMs);
    // Immediate sweep upon startup + recurring every 60s
    checkAndMarkOfflineDevices();
    setInterval(checkAndMarkOfflineDevices, 60000);
  });
}
