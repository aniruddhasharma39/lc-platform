import { Router, Response } from 'express';
import { getISTDateString } from '../lib/timeUtils';
import multer from 'multer';
import path from 'path';
import fs from 'fs';
import { prisma } from '../lib/prisma';
import { authenticate, ensureGateAccess, requireAdmin, AuthRequest } from '../middleware/auth';
import {
  isDeveloperUser,
  buildUserGateWhereClause,
  verifyGateAccess,
  verifyUserManagementAccess,
} from '../lib/railwayHierarchy';
import {
  ensureCollectionExists,
  indexStaffFace,
  searchFaceInCollection,
  compareFaceImages,
  deleteStaffFace,
  DEFAULT_SIMILARITY_THRESHOLD,
} from '../lib/rekognitionClient';
import { uploadBufferToCloudinary, deleteFromCloudinary } from '../lib/cloudinaryUploader';
import { runAttendanceRetentionSweep } from '../workers/attendanceRetentionWorker';

const router = Router();
const upload = multer({
  storage: multer.memoryStorage(),
  limits: { fileSize: 10 * 1024 * 1024 }, // 10MB limit
});

// Ensure upload directories exist
const UPLOADS_DIR = path.join(process.cwd(), 'uploads');
const FACES_DIR = path.join(UPLOADS_DIR, 'faces');
const ATTENDANCE_DIR = path.join(UPLOADS_DIR, 'attendance');

for (const dir of [UPLOADS_DIR, FACES_DIR, ATTENDANCE_DIR]) {
  if (!fs.existsSync(dir)) {
    fs.mkdirSync(dir, { recursive: true });
  }
}

/**
 * Calculates Great-Circle Distance between two coordinates in meters using the Haversine formula.
 */
export function calculateHaversineDistance(
  lat1: number,
  lon1: number,
  lat2: number,
  lon2: number
): number {
  const R = 6371e3; // Earth radius in meters
  const toRad = (deg: number) => (deg * Math.PI) / 180;

  const dLat = toRad(lat2 - lat1);
  const dLon = toRad(lon2 - lon1);
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLon / 2) * Math.sin(dLon / 2);
  const c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));

  return R * c; // Distance in meters
}

/**
 * Returns YYYY-MM-DD in IST for a given Date.
 */
export function getTodayDateString(date: Date = new Date()): string {
  return getISTDateString(date);
}

/**
 * Formats an LC gate number consistently as LC-XX.
 */
function formatGateLabel(lcNumber: string, locName?: string | null): string {
  const cleanNum = lcNumber.startsWith('LC-') ? lcNumber : `LC-${lcNumber}`;
  return locName ? `${cleanNum} (${locName})` : cleanNum;
}

/**
 * Non-blocking helper to record operational exceptions (offline sync rejections & supervisor force checkouts).
 */
async function logAttendanceException(params: {
  userId?: number | null;
  gateId?: number | null;
  stationId?: number | null;
  exceptionType: 'OFFLINE_SYNC_REJECTED' | 'SUPERVISOR_FORCE_CHECKOUT';
  punchType?: string | null;
  reasonCode: string;
  description: string;
  distanceMeters?: number | null;
  clientRecordedAt?: Date | null;
  actorUserId?: number | null;
}) {
  try {
    await prisma.attendanceExceptionLog.create({
      data: {
        userId: params.userId ?? null,
        gateId: params.gateId ?? null,
        stationId: params.stationId ?? null,
        exceptionType: params.exceptionType,
        punchType: params.punchType ?? null,
        reasonCode: params.reasonCode,
        description: params.description,
        distanceMeters: params.distanceMeters ?? null,
        clientRecordedAt: params.clientRecordedAt ?? null,
        actorUserId: params.actorUserId ?? null,
      },
    });
  } catch (err: any) {
    console.warn('[AttendanceExceptionLog] Failed to record exception log:', err?.message);
  }
}

/**
 * Resolves the target LC Gate strictly from UserGate assignment (no 400m station fallback).
 */
async function resolveStrictGateTarget(
  user: any,
  requestedGateId: number | null,
  reqUser: any
): Promise<{
  ok: true;
  gate: any;
  gateId: number;
  stationId: number;
  targetLat: number;
  targetLon: number;
  allowedRadius: number;
} | {
  ok: false;
  statusCode: number;
  code: string;
  error: string;
}> {
  const assignedList: any[] = Array.isArray(user.assignedGates) ? user.assignedGates : [];

  if (requestedGateId) {
    const isAssigned = assignedList.some((ag) => ag.gateId === requestedGateId);
    const hasScope = isAssigned || (await verifyGateAccess(reqUser, requestedGateId, prisma));
    if (!hasScope) {
      return {
        ok: false,
        statusCode: 403,
        code: 'FORBIDDEN_JURISDICTION',
        error: 'Forbidden: You are not authorized to mark attendance for this LC Gate.',
      };
    }
    const gate = await prisma.lCGate.findUnique({
      where: { id: requestedGateId },
      include: { station: true },
    });
    if (!gate) {
      return {
        ok: false,
        statusCode: 404,
        code: 'GATE_NOT_FOUND',
        error: 'LC Gate not found.',
      };
    }
    if (!gate.stationId) {
      return {
        ok: false,
        statusCode: 400,
        code: 'STATION_REQUIRED',
        error: 'Target LC Gate does not have a valid station assignment.',
      };
    }
    return {
      ok: true,
      gate,
      gateId: gate.id,
      stationId: gate.stationId,
      targetLat: gate.latitude ?? 25.5941,
      targetLon: gate.longitude ?? 85.1376,
      allowedRadius: 150,
    };
  }

  if (assignedList.length > 0 && assignedList[0].gate) {
    const gate = await prisma.lCGate.findUnique({
      where: { id: assignedList[0].gate.id },
      include: { station: true },
    });
    if (gate && gate.stationId) {
      return {
        ok: true,
        gate,
        gateId: gate.id,
        stationId: gate.stationId,
        targetLat: gate.latitude ?? 25.5941,
        targetLon: gate.longitude ?? 85.1376,
        allowedRadius: 150,
      };
    }
  }

  return {
    ok: false,
    statusCode: 403,
    code: 'NO_GATE_ASSIGNED',
    error: 'No LC Gate assigned to your account. Gate attendance is strictly limited to assigned LC gates (150m perimeter).',
  };
}

/**
 * Returns all staff members currently ON_DUTY at the given gate (latest non-rejected punch is CHECK_IN at this gate).
 */
async function getCurrentlyOnDutyAtGate(gateId: number, asOfTime?: Date) {
  const userFilter: any = {
    OR: [
      { assignedGates: { some: { gateId } } },
      { shiftAttendances: { some: { gateId } } },
    ],
  };

  const whereClause: any = {
    status: { not: 'REJECTED' },
    user: userFilter,
  };
  if (asOfTime) {
    whereClause.timestamp = { lte: asOfTime };
  }

  const latestPunches = await prisma.shiftAttendance.findMany({
    where: whereClause,
    distinct: ['userId'],
    orderBy: [{ timestamp: 'desc' }, { id: 'desc' }],
    include: {
      user: {
        select: { id: true, fullName: true, employeeId: true, designation: true },
      },
    },
  });

  return latestPunches
    .filter((p) => p.type === 'CHECK_IN' && p.gateId === gateId)
    .map((p) => ({
      attendanceId: p.id,
      userId: p.userId,
      fullName: p.user.fullName,
      employeeId: p.user.employeeId,
      designation: p.user.designation || 'Gateman',
      checkInTime: p.timestamp,
      similarityScore: p.similarityScore,
      isOfflineSync: p.isOfflineSync,
    }));
}

/**
 * Performs Amazon Rekognition 1:N anti-proxy verification + 1:1 reference comparison.
 */
async function verifyBiometricFace(user: any, imageBuffer: Buffer): Promise<{
  matched: boolean;
  proxyDetected: boolean;
  similarityScore: number;
  errorCode?: string;
  errorMessage?: string;
}> {
  let similarityScore = 0;
  let faceMatched = false;

  const staffIdentifier = user.employeeId?.trim() || `uid_${user.id}`;
  const expectedExternalId = `emp_${staffIdentifier}`.replace(/[^a-zA-Z0-9_.\-:]/g, '_');

  const searchRes = await searchFaceInCollection({
    imageBytes: imageBuffer,
    faceMatchThreshold: DEFAULT_SIMILARITY_THRESHOLD,
  });

  if (searchRes.success) {
    const isMatchedToThisUser =
      (user.faceId && searchRes.matchedFaceId === user.faceId) ||
      (searchRes.externalImageId && searchRes.externalImageId === expectedExternalId);

    if (isMatchedToThisUser) {
      if ((searchRes.similarity ?? 0) >= DEFAULT_SIMILARITY_THRESHOLD) {
        faceMatched = true;
        similarityScore = searchRes.similarity!;
      }
    } else {
      console.warn(
        `[Proxy Detection] Logged in as ${user.employeeId} (${user.fullName}), but live face matched another staff member: ${searchRes.externalImageId} (${searchRes.matchedFaceId})`
      );
      return {
        matched: false,
        proxyDetected: true,
        similarityScore: 0,
        errorCode: 'PROXY_FACE_DETECTED',
        errorMessage: 'Biometric verification failed: Captured face belongs to a different registered employee.',
      };
    }
  }

  // 1:1 Fallback comparison directly against this user's enrolled reference image
  if (!faceMatched && user.faceImageKey) {
    let refBytes: Buffer | null = null;
    if (user.faceImageKey.startsWith('http')) {
      try {
        const resp = await fetch(user.faceImageKey);
        if (resp.ok) {
          const arrayBuf = await resp.arrayBuffer();
          refBytes = Buffer.from(arrayBuf);
        }
      } catch (fetchErr: any) {
        console.warn('[Rekognition 1:1] Failed to fetch reference image:', fetchErr.message);
      }
    } else if (fs.existsSync(path.join(process.cwd(), user.faceImageKey))) {
      refBytes = fs.readFileSync(path.join(process.cwd(), user.faceImageKey));
    }

    if (refBytes) {
      const compRes = await compareFaceImages({
        sourceBytes: refBytes,
        targetBytes: imageBuffer,
        similarityThreshold: DEFAULT_SIMILARITY_THRESHOLD,
      });
      if (compRes.success && compRes.isMatch && (compRes.similarity ?? 0) >= DEFAULT_SIMILARITY_THRESHOLD) {
        faceMatched = true;
        similarityScore = compRes.similarity!;
      }
    }
  }

  if (!faceMatched) {
    return {
      matched: false,
      proxyDetected: false,
      similarityScore: Math.round(similarityScore),
      errorCode: 'FACE_NOT_MATCHED',
      errorMessage: 'Facial verification failed: Face does not match the registered profile.',
    };
  }

  return {
    matched: true,
    proxyDetected: false,
    similarityScore: Math.round(similarityScore * 10) / 10,
  };
}

// =========================================================================
// 1. FACE ENROLLMENT WORKFLOW
// =========================================================================

/**
 * GET /api/v1/attendance/enrollment-status
 * Checks whether the logged-in Gateman or Restkeeper has registered their face.
 */
router.get('/enrollment-status', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    const user = await prisma.user.findUnique({
      where: { id: req.user!.id },
      select: {
        id: true,
        employeeId: true,
        fullName: true,
        isFaceEnrolled: true,
        faceId: true,
        faceImageKey: true,
        faceEnrolledAt: true,
        faceEnrollConfidence: true,
      },
    });

    if (!user) {
      return res.status(404).json({ error: 'User not found' });
    }

    return res.json({
      success: true,
      isFaceEnrolled: user.isFaceEnrolled,
      faceId: user.faceId,
      faceImageKey: user.faceImageKey,
      faceEnrolledAt: user.faceEnrolledAt,
      faceEnrollConfidence: user.faceEnrollConfidence,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to fetch enrollment status' });
  }
});

/**
 * POST /api/v1/attendance/enroll-face
 * Registers a user's face in Amazon Rekognition Collection and locks the profile.
 */
router.post('/enroll-face', authenticate, upload.single('image'), async (req: AuthRequest, res: Response) => {
  try {
    const user = await prisma.user.findUnique({
      where: { id: req.user!.id },
      select: { id: true, employeeId: true, fullName: true, isFaceEnrolled: true, faceImageKey: true },
    });

    if (!user) {
      return res.status(404).json({ error: 'User not found' });
    }

    if (user.isFaceEnrolled) {
      return res.status(400).json({
        error: 'Face is already enrolled. Any changes require PWI / CPWI or Administrator approval.',
      });
    }

    let imageBuffer: Buffer | null = null;
    if (req.file && req.file.buffer) {
      imageBuffer = req.file.buffer;
    } else if (req.body.imageBase64) {
      const cleanBase64 = req.body.imageBase64.replace(/^data:image\/\w+;base64,/, '');
      imageBuffer = Buffer.from(cleanBase64, 'base64');
    }

    if (!imageBuffer) {
      return res.status(400).json({ error: 'No image provided. Please upload a clear front-facing selfie.' });
    }

    // 1. Ensure Rekognition Collection exists
    await ensureCollectionExists();

    // 2. Index Face in Amazon Rekognition
    const staffIdentifier = user.employeeId?.trim() || `uid_${user.id}`;
    const indexResult = await indexStaffFace({
      imageBytes: imageBuffer,
      employeeId: staffIdentifier,
    });

    if (!indexResult.success || !indexResult.faceId) {
      return res.status(400).json({
        error: indexResult.error || 'Face indexing failed. Ensure proper lighting and a clear front-facing pose.',
      });
    }

    // 3. Purge any previous face image from Cloudinary to keep media library clean
    if (user.faceImageKey) {
      await deleteFromCloudinary(user.faceImageKey);
    }

    // 4. Stream reference face photo to Cloudinary CDN (Zero local EC2 storage)
    let faceCloudinaryUrl: string | null = null;
    try {
      const uploadRes = await uploadBufferToCloudinary(imageBuffer, {
        folder: 'lc_platform/face_profiles',
        publicIdPrefix: `face_${user.id}_${user.employeeId}`,
        tags: ['lc-platform', 'face-profile', `emp_${user.employeeId}`],
        maxDimension: 800,
      });
      faceCloudinaryUrl = uploadRes.secureUrl;
    } catch (cldErr: any) {
      console.warn('[Cloudinary] Face profile upload failed, continuing with Rekognition FaceId:', cldErr.message);
    }

    // 5. Update user record with Rekognition FaceId and lock profile
    const updatedUser = await prisma.user.update({
      where: { id: user.id },
      data: {
        isFaceEnrolled: true,
        faceId: indexResult.faceId,
        faceImageKey: faceCloudinaryUrl,
        faceEnrolledAt: new Date(),
        faceEnrollConfidence: indexResult.confidence || 99.0,
      },
    });

    return res.json({
      success: true,
      message: 'Facial biometric profile successfully registered and locked.',
      faceId: updatedUser.faceId,
      confidence: updatedUser.faceEnrollConfidence,
      photoUrl: updatedUser.faceImageKey,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Face enrollment failed' });
  }
});

// =========================================================================
// 2. DAILY SHIFT & DUTY LOOKUP
// =========================================================================

/**
 * GET /api/v1/attendance/active-duty
 * Returns assigned LC Gate, 150m perimeter, roster-free duty status, live reliever handover status, and today's sessions.
 */
router.get('/active-duty', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    const today = getTodayDateString();
    const userId = req.user!.id;
    const requestedGateId = req.query.gateId ? parseInt(req.query.gateId as string, 10) : null;

    const user = await prisma.user.findUnique({
      where: { id: userId },
      include: {
        station: true,
        assignedGates: { include: { gate: { include: { station: true } } } },
      },
    });

    if (!user) {
      return res.status(404).json({ error: 'User not found' });
    }

    const assignedGatesList = user.assignedGates
      .filter((ag) => ag.gate)
      .map((ag) => ({
        id: ag.gate.id,
        lcNumber: ag.gate.lcNumber,
        name: formatGateLabel(ag.gate.lcNumber, ag.gate.locationName),
        locationName: ag.gate.locationName,
        latitude: ag.gate.latitude ?? 25.5941,
        longitude: ag.gate.longitude ?? 85.1376,
        stationId: ag.gate.stationId,
        stationName: ag.gate.station?.name || null,
      }));

    // Check latest attendance record (across all days so overnight/multi-day unclosed shifts stay visible)
    const latestAttendance = await prisma.shiftAttendance.findFirst({
      where: { userId, status: { not: 'REJECTED' } },
      orderBy: [{ timestamp: 'desc' }, { id: 'desc' }],
      include: { gate: true },
    });

    const isCurrentlyOnDuty = Boolean(latestAttendance && latestAttendance.type === 'CHECK_IN');
    const checkIn = isCurrentlyOnDuty ? latestAttendance : null;
    const checkOut = !isCurrentlyOnDuty && latestAttendance?.type === 'CHECK_OUT' ? latestAttendance : null;
    const dutyStatus = isCurrentlyOnDuty ? 'ON_DUTY' : 'PENDING_CHECK_IN';

    // Determine target gate: if currently ON_DUTY use checkIn.gateId, else requested or primary assigned gate
    const effectiveRequestedGateId = requestedGateId || (checkIn?.gateId ?? null);
    const gateResolution = await resolveStrictGateTarget(user, effectiveRequestedGateId, req.user!);

    // Build chronological sessions for today (plus open overnight checkIn if applicable)
    const todayPunches = await prisma.shiftAttendance.findMany({
      where: {
        userId,
        date: today,
        status: { not: 'REJECTED' },
      },
      include: {
        gate: { select: { id: true, lcNumber: true, locationName: true } },
      },
      orderBy: [{ timestamp: 'asc' }, { id: 'asc' }],
    });

    const todaySessions: any[] = [];
    let pendingOpen: any = null;
    for (const p of todayPunches) {
      if (p.type === 'CHECK_IN') {
        if (pendingOpen) {
          todaySessions.push({
            checkIn: pendingOpen,
            checkOut: null,
            durationMinutes: null,
            status: 'ON_DUTY',
          });
        }
        pendingOpen = p;
      } else if (p.type === 'CHECK_OUT') {
        if (pendingOpen) {
          const durationMinutes = Math.max(
            0,
            Math.round((p.timestamp.getTime() - pendingOpen.timestamp.getTime()) / 60000)
          );
          todaySessions.push({
            checkIn: pendingOpen,
            checkOut: p,
            durationMinutes,
            status: 'COMPLETED',
          });
          pendingOpen = null;
        } else {
          // Overnight check-out closing yesterday's check-in
          todaySessions.push({
            checkIn: null,
            checkOut: p,
            durationMinutes: null,
            status: 'COMPLETED',
          });
        }
      }
    }
    if (pendingOpen) {
      todaySessions.push({
        checkIn: pendingOpen,
        checkOut: null,
        durationMinutes: Math.max(0, Math.round((Date.now() - pendingOpen.timestamp.getTime()) / 60000)),
        status: 'ON_DUTY',
      });
    } else if (isCurrentlyOnDuty && checkIn && checkIn.date !== today) {
      todaySessions.push({
        checkIn,
        checkOut: null,
        durationMinutes: Math.max(0, Math.round((Date.now() - checkIn.timestamp.getTime()) / 60000)),
        status: 'ON_DUTY',
      });
    }

    if (!gateResolution.ok) {
      return res.json({
        success: true,
        today,
        noGateAssigned: true,
        gateAssignmentError: gateResolution.error,
        user: {
          id: user.id,
          fullName: user.fullName,
          employeeId: user.employeeId,
          designation: user.designation,
          isFaceEnrolled: user.isFaceEnrolled,
        },
        assignedGates: assignedGatesList,
        roster: null,
        targetLocation: null,
        allowedRadius: 150,
        dutyStatus: 'NO_GATE_ASSIGNED',
        checkIn,
        checkOut,
        todaySessions,
        handoverContext: null,
      });
    }

    const activeGate = gateResolution.gate;
    const targetLocation = {
      type: 'GATE',
      id: activeGate.id,
      lcNumber: activeGate.lcNumber,
      name: formatGateLabel(activeGate.lcNumber, activeGate.locationName),
      latitude: activeGate.latitude ?? 25.5941,
      longitude: activeGate.longitude ?? 85.1376,
    };

    // Roster-free live handover context: check which OTHER gatemen are currently ON_DUTY at this gate
    const gateOnDuty = await getCurrentlyOnDutyAtGate(activeGate.id);
    const otherOnDuty = gateOnDuty.filter((g) => g.userId !== userId);

    // Fetch other gatemen assigned to this gate so offline Check-Out lets A pick/confirm who arrived
    const otherAssignedRows = await prisma.userGate.findMany({
      where: {
        gateId: activeGate.id,
        userId: { not: userId },
        user: { status: 'APPROVED' },
      },
      include: {
        user: {
          select: { id: true, fullName: true, employeeId: true, designation: true },
        },
      },
    });

    const handoverContext = {
      gateId: activeGate.id,
      gateName: activeGate.lcNumber.startsWith('LC-') ? activeGate.lcNumber : `LC-${activeGate.lcNumber}`,
      onDutyCount: gateOnDuty.length,
      isRelieverCheckedIn: otherOnDuty.length > 0,
      relievers: otherOnDuty,
      reliever: otherOnDuty[0]
        ? {
            id: otherOnDuty[0].userId,
            fullName: otherOnDuty[0].fullName,
            employeeId: otherOnDuty[0].employeeId,
            designation: otherOnDuty[0].designation,
          }
        : null,
      relieverCheckInTime: otherOnDuty[0]?.checkInTime || null,
      gateStaffMembers: otherAssignedRows.map((r) => ({
        id: r.user.id,
        fullName: r.user.fullName,
        employeeId: r.user.employeeId,
        designation: r.user.designation || 'Gateman',
      })),
    };

    return res.json({
      success: true,
      today,
      noGateAssigned: false,
      user: {
        id: user.id,
        fullName: user.fullName,
        employeeId: user.employeeId,
        designation: user.designation,
        isFaceEnrolled: user.isFaceEnrolled,
      },
      assignedGates: assignedGatesList,
      roster: null, // Roster is decoupled from Attendance
      targetLocation,
      allowedRadius: 150,
      dutyStatus,
      checkIn,
      checkOut,
      todaySessions,
      handoverContext,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to fetch active duty' });
  }
});

// =========================================================================
// 3. DAILY SHIFT ATTENDANCE MARKING (CHECK-IN / CHECK-OUT)
// =========================================================================

/**
 * POST /api/v1/attendance/mark
 * Marks Check-In or Check-Out with strict gate-only 150m geofence, Rekognition face match,
 * and reliever handover lock on Check-Out.
 */
router.post('/mark', authenticate, upload.single('image'), async (req: AuthRequest, res: Response) => {
  try {
    const {
      type,
      latitude,
      longitude,
      accuracyMeters,
      isMockedLocation: reqIsMockedLocation,
      isOfflineSync: reqIsOfflineSync,
      clientRecordedAt: reqClientRecordedAt,
      clientPunchId: reqClientPunchId,
      gateId,
      relieverDescription: reqRelieverDescription,
    } = req.body;

    if (reqClientPunchId) {
      const existing = await prisma.shiftAttendance.findUnique({
        where: { clientPunchId: String(reqClientPunchId) },
        include: {
          gate: true,
          station: true,
          user: { select: { fullName: true, employeeId: true, designation: true } },
        },
      });
      if (existing) {
        return res.json({
          success: true,
          alreadySynced: true,
          message: 'Attendance punch already recorded earlier.',
          attendance: existing,
        });
      }
    }

    const isMock = reqIsMockedLocation === true || reqIsMockedLocation === 'true';
    if (isMock) {
      return res.status(403).json({
        success: false,
        code: 'MOCK_LOCATION_DETECTED',
        error: 'Security alert: Simulated / Mock GPS location detected. Attendance cannot be recorded using simulated coordinates.',
      });
    }

    if (!type || !['CHECK_IN', 'CHECK_OUT'].includes(type)) {
      return res.status(400).json({ error: 'Attendance type must be CHECK_IN or CHECK_OUT' });
    }

    if (latitude === undefined || longitude === undefined) {
      return res.status(400).json({ error: 'GPS coordinates (latitude and longitude) are required' });
    }

    const userLat = parseFloat(latitude);
    const userLon = parseFloat(longitude);
    if (isNaN(userLat) || isNaN(userLon)) {
      return res.status(400).json({ error: 'Invalid GPS coordinates format' });
    }

    const user = await prisma.user.findUnique({
      where: { id: req.user!.id },
      include: {
        station: true,
        assignedGates: { include: { gate: true } },
      },
    });

    if (!user) {
      return res.status(404).json({ error: 'User not found' });
    }

    if (!user.isFaceEnrolled || !user.faceId) {
      return res.status(403).json({
        error: 'Mandatory Facial Biometric Registration required before marking gate attendance.',
        needsEnrollment: true,
      });
    }

    // Strict shift sequence state lock
    const lastAttendance = await prisma.shiftAttendance.findFirst({
      where: { userId: user.id, status: { not: 'REJECTED' } },
      orderBy: [{ timestamp: 'desc' }, { id: 'desc' }],
      include: { gate: true },
    });

    if (type === 'CHECK_IN') {
      if (lastAttendance && lastAttendance.type === 'CHECK_IN') {
        return res.status(400).json({
          success: false,
          code: 'ACTIVE_DUTY_UNCLOSED',
          error: `You are already checked in (${lastAttendance.date}). Please complete Check-Out first.`,
        });
      }
    } else if (type === 'CHECK_OUT') {
      if (!lastAttendance || lastAttendance.type !== 'CHECK_IN') {
        return res.status(400).json({
          success: false,
          code: 'NO_ACTIVE_CHECKIN',
          error: 'No active Check-In found. You must mark Check-In before marking Check-Out.',
        });
      }
    }

    // Resolve gate strictly (never 400m station fallback). On CHECK_OUT, default to the gate where user checked in.
    const requestedGateId = gateId
      ? parseInt(gateId, 10)
      : (type === 'CHECK_OUT' && lastAttendance?.gateId ? lastAttendance.gateId : null);
    const gateRes = await resolveStrictGateTarget(user, requestedGateId, req.user!);
    if (!gateRes.ok) {
      return res.status(gateRes.statusCode).json({
        success: false,
        code: gateRes.code,
        error: gateRes.error,
      });
    }

    // Handover Lock: on CHECK_OUT, at least 1 OTHER gateman must be currently ON_DUTY at the same gate
    let otherRelievers: Awaited<ReturnType<typeof getCurrentlyOnDutyAtGate>> = [];
    if (type === 'CHECK_OUT') {
      const gateOnDuty = await getCurrentlyOnDutyAtGate(gateRes.gateId);
      otherRelievers = gateOnDuty.filter((g) => g.userId !== user.id);
      if (otherRelievers.length === 0) {
        return res.status(400).json({
          success: false,
          code: 'NO_RELIEVER_ON_DUTY',
          error: `Cannot Check-Out yet: Another gateman assigned to ${formatGateLabel(gateRes.gate.lcNumber)} must Check-In first before you can check out.`,
        });
      }
    }

    // Haversine Distance Check (strict 150m LC Gate perimeter)
    const distanceMeters = calculateHaversineDistance(userLat, userLon, gateRes.targetLat, gateRes.targetLon);
    if (distanceMeters > gateRes.allowedRadius) {
      return res.status(403).json({
        success: false,
        code: 'GEOFENCE_BREACH',
        distanceMeters: Math.round(distanceMeters),
        allowedRadius: gateRes.allowedRadius,
        error: `Geofence breach: You are ${Math.round(distanceMeters)}m away from ${formatGateLabel(gateRes.gate.lcNumber)} (max allowed: ${gateRes.allowedRadius}m).`,
      });
    }

    // Extract selfie image buffer & run biometric match
    let imageBuffer: Buffer | null = null;
    if (req.file && req.file.buffer) {
      imageBuffer = req.file.buffer;
    } else if (req.body.imageBase64) {
      const cleanBase64 = String(req.body.imageBase64).replace(/^data:image\/\w+;base64,/, '');
      imageBuffer = Buffer.from(cleanBase64, 'base64');
    }
    if (!imageBuffer) {
      return res.status(400).json({ error: 'Live selfie image is required for biometric attendance.' });
    }

    const bioRes = await verifyBiometricFace(user, imageBuffer);
    if (!bioRes.matched) {
      return res.status(422).json({
        success: false,
        code: bioRes.errorCode || 'FACE_NOT_MATCHED',
        similarityScore: bioRes.similarityScore,
        threshold: DEFAULT_SIMILARITY_THRESHOLD,
        error: bioRes.errorMessage || 'Facial verification failed.',
      });
    }

    // Upload verified selfie thumbnail to Cloudinary
    let selfieUrl: string | null = null;
    try {
      const uploadRes = await uploadBufferToCloudinary(imageBuffer, {
        folder: 'lc_platform/attendance',
        publicIdPrefix: `att_${type.toLowerCase()}_u${user.id}_${user.employeeId}`,
        tags: ['lc-platform', 'attendance', type.toLowerCase()],
        maxDimension: 800,
      });
      selfieUrl = uploadRes.secureUrl;
    } catch (cldErr: any) {
      console.warn('[Cloudinary] Attendance selfie upload failed, preserving biometric match log:', cldErr.message);
    }

    let punchTime = new Date();
    if (reqClientRecordedAt) {
      const parsedTime = new Date(reqClientRecordedAt);
      if (!isNaN(parsedTime.getTime())) {
        punchTime = parsedTime;
      }
    }
    const today = getTodayDateString(punchTime);
    const recordDate = (type === 'CHECK_OUT' && lastAttendance?.type === 'CHECK_IN')
      ? lastAttendance.date
      : today;

    const relieverSummary = type === 'CHECK_OUT'
      ? (reqRelieverDescription?.toString().trim() || `Relieved on-site by ${otherRelievers.map((r) => r.fullName).join(', ')}`)
      : null;

    const attendance = await prisma.shiftAttendance.create({
      data: {
        userId: user.id,
        rosterId: null,
        gateId: gateRes.gateId,
        stationId: gateRes.stationId,
        date: recordDate,
        shiftName: 'Gate Duty',
        type,
        timestamp: punchTime,
        latitude: userLat,
        longitude: userLon,
        distanceMeters: Math.round(distanceMeters * 10) / 10,
        geofencePassed: true,
        accuracyMeters: accuracyMeters ? parseFloat(accuracyMeters) : null,
        isMockedLocation: false,
        isOfflineSync: reqIsOfflineSync === true || reqIsOfflineSync === 'true',
        clientRecordedAt: reqClientRecordedAt ? punchTime : null,
        clientPunchId: reqClientPunchId ? String(reqClientPunchId) : null,
        relieverUserId: otherRelievers[0]?.userId ?? null,
        relieverDescription: relieverSummary,
        similarityScore: bioRes.similarityScore,
        livenessPassed: true,
        status: 'PRESENT',
        minutesLate: 0,
        selfieUrl,
      },
      include: {
        gate: true,
        station: true,
        user: { select: { fullName: true, employeeId: true, designation: true } },
      },
    });

    return res.json({
      success: true,
      message: `${type === 'CHECK_IN' ? 'Check-In' : 'Check-Out'} verified and recorded successfully.`,
      attendance,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Attendance submission failed' });
  }
});

/**
 * POST /api/v1/attendance/sync-offline
 * Synchronizes queued offline Check-In / Check-Out punches chronologically with strict
 * face, GPS, geofence (150m), sequence, and reliever verification (zero MANUAL_PENDING fallback).
 */
router.post('/sync-offline', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    const { punches } = req.body;
    if (!punches || !Array.isArray(punches) || punches.length === 0) {
      return res.status(400).json({ error: 'Array of punches is required' });
    }

    const user = await prisma.user.findUnique({
      where: { id: req.user!.id },
      include: {
        station: true,
        assignedGates: { include: { gate: true } },
      },
    });
    if (!user) {
      return res.status(404).json({ error: 'User not found' });
    }

    // Sort chronologically by clientRecordedAt so CHECK_IN precedes CHECK_OUT accurately
    const sortedPunches = [...punches].sort((a, b) => {
      const tA = a?.clientRecordedAt ? new Date(a.clientRecordedAt).getTime() : 0;
      const tB = b?.clientRecordedAt ? new Date(b.clientRecordedAt).getTime() : 0;
      return tA - tB;
    });

    const DUAL_OFFLINE_RELIEVER_GRACE_MS = 2 * 60 * 60 * 1000; // 2 hours
    const results: any[] = [];

    for (const p of sortedPunches) {
      const clientPunchId = p?.clientPunchId ? String(p.clientPunchId) : undefined;
      try {
        const {
          type,
          latitude,
          longitude,
          accuracyMeters,
          isMockedLocation,
          gateId,
          clientRecordedAt,
          imageBase64,
          relieverDescription,
          relieverUserId,
        } = p;

        if (clientPunchId) {
          const existing = await prisma.shiftAttendance.findUnique({
            where: { clientPunchId },
          });
          if (existing) {
            results.push({
              success: true,
              retryable: false,
              alreadySynced: true,
              clientPunchId,
              attendanceId: existing.id,
              type: existing.type,
              date: existing.date,
            });
            continue;
          }
        }

        let punchTime = new Date();
        if (clientRecordedAt) {
          const parsed = new Date(clientRecordedAt);
          if (!isNaN(parsed.getTime())) punchTime = parsed;
        }
        const punchDate = getISTDateString(punchTime);

        if (!type || !['CHECK_IN', 'CHECK_OUT'].includes(type)) {
          results.push({
            success: false,
            retryable: false,
            clientPunchId,
            error: 'INVALID_TYPE',
            message: 'Invalid punch type.',
          });
          continue;
        }

        const requestedGateId = gateId ? parseInt(gateId, 10) : null;
        const gateRes = await resolveStrictGateTarget(user, requestedGateId, req.user!);
        if (!gateRes.ok) {
          await logAttendanceException({
            userId: user.id,
            gateId: requestedGateId,
            stationId: user.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: gateRes.code,
            description: `${user.fullName} offline ${type} rejected: ${gateRes.error}`,
            clientRecordedAt: punchTime,
          });
          results.push({
            success: false,
            retryable: false,
            clientPunchId,
            error: gateRes.code,
            message: gateRes.error,
          });
          continue;
        }

        if (isMockedLocation === true || isMockedLocation === 'true') {
          const msg = 'Mock / Fake GPS location detected on offline punch.';
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: 'MOCK_GPS_DETECTED',
            description: `${user.fullName} offline ${type} at ${formatGateLabel(gateRes.gate.lcNumber)} rejected: ${msg}`,
            clientRecordedAt: punchTime,
          });
          results.push({ success: false, retryable: false, clientPunchId, error: 'MOCK_GPS_DETECTED', message: msg });
          continue;
        }

        const userLat = parseFloat(latitude);
        const userLon = parseFloat(longitude);
        if (isNaN(userLat) || isNaN(userLon)) {
          const msg = 'Invalid GPS coordinates recorded in offline punch.';
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: 'INVALID_COORDINATES',
            description: `${user.fullName} offline ${type} rejected: ${msg}`,
            clientRecordedAt: punchTime,
          });
          results.push({ success: false, retryable: false, clientPunchId, error: 'INVALID_COORDINATES', message: msg });
          continue;
        }

        if (!user.isFaceEnrolled || !user.faceId) {
          const msg = 'Face biometrics not enrolled on this account.';
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: 'USER_NOT_ENROLLED',
            description: `${user.fullName} offline ${type} rejected: ${msg}`,
            clientRecordedAt: punchTime,
          });
          results.push({ success: false, retryable: false, clientPunchId, error: 'USER_NOT_ENROLLED', message: msg });
          continue;
        }

        const distanceMeters = calculateHaversineDistance(userLat, userLon, gateRes.targetLat, gateRes.targetLon);
        if (distanceMeters > gateRes.allowedRadius) {
          const msg = `Geofence breach: ${Math.round(distanceMeters)}m from ${formatGateLabel(gateRes.gate.lcNumber)} (max allowed: ${gateRes.allowedRadius}m).`;
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: 'GEOFENCE_BREACH',
            description: `${user.fullName} offline ${type} rejected: ${msg}`,
            distanceMeters: Math.round(distanceMeters),
            clientRecordedAt: punchTime,
          });
          results.push({
            success: false,
            retryable: false,
            clientPunchId,
            error: 'GEOFENCE_BREACH',
            message: msg,
            distanceMeters: Math.round(distanceMeters),
          });
          continue;
        }

        if (!imageBase64) {
          const msg = 'Missing live camera photo in offline punch.';
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: 'FACE_IMAGE_MISSING',
            description: `${user.fullName} offline ${type} rejected: ${msg}`,
            clientRecordedAt: punchTime,
          });
          results.push({ success: false, retryable: false, clientPunchId, error: 'FACE_IMAGE_MISSING', message: msg });
          continue;
        }

        const cleanBase64 = String(imageBase64).replace(/^data:image\/\w+;base64,/, '');
        const imageBuffer = Buffer.from(cleanBase64, 'base64');

        // Run strict biometric verification (1:N + 1:1)
        const bioRes = await verifyBiometricFace(user, imageBuffer);
        if (!bioRes.matched) {
          const errCode = bioRes.errorCode || 'FACE_NOT_MATCHED';
          const msg = bioRes.errorMessage || 'Face verification failed against registered biometrics.';
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: errCode,
            description: `${user.fullName} offline ${type} at ${formatGateLabel(gateRes.gate.lcNumber)} rejected: ${msg}`,
            distanceMeters: Math.round(distanceMeters),
            clientRecordedAt: punchTime,
          });
          results.push({
            success: false,
            retryable: false,
            clientPunchId,
            error: errCode,
            message: msg,
          });
          continue;
        }

        // Sequence verification up to punchTime
        const priorPunch = await prisma.shiftAttendance.findFirst({
          where: {
            userId: user.id,
            status: { not: 'REJECTED' },
            timestamp: { lte: punchTime },
          },
          orderBy: [{ timestamp: 'desc' }, { id: 'desc' }],
        });

        if (type === 'CHECK_IN' && priorPunch && priorPunch.type === 'CHECK_IN') {
          const msg = 'You were already checked in without an open Check-Out before this punch.';
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: 'ACTIVE_DUTY_UNCLOSED',
            description: `${user.fullName} offline CHECK_IN rejected: ${msg}`,
            clientRecordedAt: punchTime,
          });
          results.push({ success: false, retryable: false, clientPunchId, error: 'ACTIVE_DUTY_UNCLOSED', message: msg });
          continue;
        }

        if (type === 'CHECK_OUT' && (!priorPunch || priorPunch.type !== 'CHECK_IN')) {
          const msg = 'No active Check-In found to pair with this Check-Out.';
          await logAttendanceException({
            userId: user.id,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            exceptionType: 'OFFLINE_SYNC_REJECTED',
            punchType: type,
            reasonCode: 'NO_ACTIVE_CHECKIN',
            description: `${user.fullName} offline CHECK_OUT rejected: ${msg}`,
            clientRecordedAt: punchTime,
          });
          results.push({ success: false, retryable: false, clientPunchId, error: 'NO_ACTIVE_CHECKIN', message: msg });
          continue;
        }

        // Reliever Handover Verification on Offline CHECK_OUT
        let matchedRelieverUserId: number | null = relieverUserId ? parseInt(relieverUserId, 10) : null;
        let finalRelieverDesc: string | null = relieverDescription ? String(relieverDescription).trim() : null;

        if (type === 'CHECK_OUT') {
          const onDutyAtPunchTime = await getCurrentlyOnDutyAtGate(gateRes.gateId, punchTime);
          const otherRelievers = onDutyAtPunchTime.filter((g) => g.userId !== user.id);

          if (otherRelievers.length === 0) {
            const ageMs = Date.now() - punchTime.getTime();
            if (finalRelieverDesc && ageMs >= 0 && ageMs < DUAL_OFFLINE_RELIEVER_GRACE_MS) {
              // Dual-offline protection: A's face & GPS passed, keep safely in phone queue briefly until B's offline CHECK_IN reaches cloud
              results.push({
                success: false,
                retryable: true,
                clientPunchId,
                error: 'WAITING_RELIEVER_SYNC',
                message: 'Face & GPS verified. Waiting for incoming reliever Check-In to upload before confirming Check-Out.',
              });
              continue;
            }

            const msg = 'No other gateman had checked in at this gate at the time of Check-Out.';
            await logAttendanceException({
              userId: user.id,
              gateId: gateRes.gateId,
              stationId: gateRes.stationId,
              exceptionType: 'OFFLINE_SYNC_REJECTED',
              punchType: type,
              reasonCode: 'NO_RELIEVER_ON_DUTY',
              description: `${user.fullName} offline CHECK_OUT at ${formatGateLabel(gateRes.gate.lcNumber)} rejected: ${msg}${finalRelieverDesc ? ` (Note entered: "${finalRelieverDesc}")` : ''}`,
              distanceMeters: Math.round(distanceMeters),
              clientRecordedAt: punchTime,
            });
            results.push({
              success: false,
              retryable: false,
              clientPunchId,
              error: 'NO_RELIEVER_ON_DUTY',
              message: msg,
            });
            continue;
          }

          matchedRelieverUserId = matchedRelieverUserId || otherRelievers[0].userId;
          if (!finalRelieverDesc) {
            finalRelieverDesc = `Relieved by ${otherRelievers.map((r) => r.fullName).join(', ')}`;
          }
        }

        let selfieUrl: string | null = null;
        try {
          const uploadRes = await uploadBufferToCloudinary(imageBuffer, {
            folder: 'lc_platform/attendance_offline',
            publicIdPrefix: `att_offline_${type.toLowerCase()}_u${user.id}_${user.employeeId}`,
            tags: ['lc-platform', 'offline-sync', type.toLowerCase()],
            maxDimension: 800,
          });
          selfieUrl = uploadRes.secureUrl;
        } catch (_) {}

        const recordDate = (type === 'CHECK_OUT' && priorPunch?.type === 'CHECK_IN')
          ? priorPunch.date
          : punchDate;

        const attendance = await prisma.shiftAttendance.create({
          data: {
            userId: user.id,
            rosterId: null,
            gateId: gateRes.gateId,
            stationId: gateRes.stationId,
            date: recordDate,
            shiftName: 'Gate Duty',
            type,
            timestamp: punchTime,
            latitude: userLat,
            longitude: userLon,
            distanceMeters: Math.round(distanceMeters * 10) / 10,
            geofencePassed: true,
            accuracyMeters: accuracyMeters ? parseFloat(accuracyMeters) : null,
            isMockedLocation: false,
            isOfflineSync: true,
            clientRecordedAt: punchTime,
            clientPunchId: clientPunchId || null,
            relieverUserId: matchedRelieverUserId,
            relieverDescription: finalRelieverDesc,
            similarityScore: bioRes.similarityScore,
            livenessPassed: true,
            status: 'PRESENT',
            minutesLate: 0,
            selfieUrl,
          },
        });

        results.push({
          success: true,
          retryable: false,
          clientPunchId,
          attendanceId: attendance.id,
          type,
          date: recordDate,
        });
      } catch (innerErr: any) {
        results.push({
          success: false,
          retryable: true,
          clientPunchId,
          error: 'SERVER_RETRY',
          message: innerErr.message || 'Temporary server error during offline sync',
        });
      }
    }

    return res.json({
      success: true,
      message: `Synchronized ${results.filter((r) => r.success).length} of ${sortedPunches.length} offline punches.`,
      results,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Offline attendance sync failed' });
  }
});

// =========================================================================
// 4. SUPERVISOR EMERGENCY RELEASE & LIVE GATE MATRIX (ROSTER-FREE)
// =========================================================================

/**
 * POST /api/v1/attendance/supervisor-force-checkout
 * Allows PWI / CPWI / Admin to force-close a stuck ON_DUTY session if a gateman's phone dies/breaks.
 */
router.post('/supervisor-force-checkout', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    if (!isPwiOrCpwi(req.user)) {
      return res.status(403).json({
        error: 'Forbidden: Only PWI / CPWI / Admin supervisors can end duty on behalf of staff.',
      });
    }

    const { userId: targetUserIdRaw, gateId: gateIdRaw, reason } = req.body;
    const targetUserId = targetUserIdRaw ? parseInt(targetUserIdRaw, 10) : null;
    const gateId = gateIdRaw ? parseInt(gateIdRaw, 10) : null;

    if (!targetUserId) {
      return res.status(400).json({ error: 'Target userId is required.' });
    }
    if (!reason || String(reason).trim().length < 5) {
      return res.status(400).json({ error: 'A detailed reason (at least 5 characters) is required for Emergency End Duty.' });
    }

    const lastAttendance = await prisma.shiftAttendance.findFirst({
      where: { userId: targetUserId, status: { not: 'REJECTED' } },
      orderBy: [{ timestamp: 'desc' }, { id: 'desc' }],
      include: {
        gate: true,
        user: { select: { id: true, fullName: true, employeeId: true } },
      },
    });

    if (!lastAttendance || lastAttendance.type !== 'CHECK_IN') {
      return res.status(400).json({ error: 'Selected gateman does not have an active ON_DUTY session to close.' });
    }

    const effectiveGateId = gateId || lastAttendance.gateId;
    if (effectiveGateId && !isDeveloperUser(req.user)) {
      if (!(await ensureGateAccess(req, res, effectiveGateId))) return;
    }

    const cleanReason = String(reason).trim();
    const gate = effectiveGateId
      ? await prisma.lCGate.findUnique({ where: { id: effectiveGateId } })
      : null;

    const forceCheckOut = await prisma.shiftAttendance.create({
      data: {
        userId: targetUserId,
        rosterId: null,
        gateId: effectiveGateId,
        stationId: gate?.stationId || lastAttendance.stationId,
        date: lastAttendance.date,
        shiftName: lastAttendance.shiftName || 'Gate Duty',
        type: 'CHECK_OUT',
        timestamp: new Date(),
        latitude: gate?.latitude ?? lastAttendance.latitude,
        longitude: gate?.longitude ?? lastAttendance.longitude,
        distanceMeters: 0,
        geofencePassed: true,
        livenessPassed: false,
        status: 'FORCE_CLOSED',
        minutesLate: 0,
        approvedById: req.user!.id,
        approvedAt: new Date(),
        relieverDescription: `Supervisor Emergency End Duty: ${cleanReason}`,
      },
    });

    const supervisorUser = await prisma.user.findUnique({
      where: { id: req.user!.id },
      select: { fullName: true, employeeId: true },
    });

    await logAttendanceException({
      userId: targetUserId,
      gateId: effectiveGateId,
      stationId: gate?.stationId || lastAttendance.stationId,
      exceptionType: 'SUPERVISOR_FORCE_CHECKOUT',
      punchType: 'CHECK_OUT',
      reasonCode: 'SUPERVISOR_FORCE_CHECKOUT',
      description: `Supervisor (${supervisorUser?.fullName || supervisorUser?.employeeId || `User #${req.user!.id}`}) emergency-closed ON_DUTY session for ${lastAttendance.user.fullName} at ${gate ? formatGateLabel(gate.lcNumber) : 'LC Gate'}. Reason: ${cleanReason}`,
      actorUserId: req.user!.id,
    });

    return res.json({
      success: true,
      message: `Emergency End Duty completed for ${lastAttendance.user.fullName}.`,
      attendance: forceCheckOut,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to complete supervisor emergency checkout' });
  }
});

/**
 * GET /api/v1/attendance/station-matrix
 * Roster-free real-time staffing matrix for all LC gates in the supervisor's jurisdiction.
 */
router.get('/station-matrix', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    const today = getTodayDateString();
    const user = await prisma.user.findUnique({
      where: { id: req.user!.id },
      include: { station: true, role: true },
    });

    const requestedStationId = req.query.stationId ? parseInt(req.query.stationId as string, 10) : null;
    let stationId = requestedStationId || user?.stationId || null;

    const gateScopeWhere = await buildUserGateWhereClause(req.user, prisma);

    const accessibleStations = await prisma.station.findMany({
      where: { gates: { some: gateScopeWhere } },
      select: { id: true, name: true, code: true, division: true },
      orderBy: { name: 'asc' },
    });

    if ((!stationId || (!requestedStationId && !accessibleStations.some((s) => s.id === stationId))) && accessibleStations.length > 0) {
      stationId = accessibleStations[0].id;
    }
    if (requestedStationId && !accessibleStations.some((s) => s.id === requestedStationId) && !isDeveloperUser(req.user)) {
      return res.status(403).json({ error: 'Forbidden: Station is outside your hierarchical jurisdiction.' });
    }

    if (!stationId) {
      return res.json({
        success: true,
        today,
        stationId: null,
        stations: accessibleStations,
        gateCount: 0,
        matrix: [],
      });
    }

    const gates = await prisma.lCGate.findMany({
      where: { AND: [{ stationId }, gateScopeWhere] },
      include: {
        shiftAttendances: {
          where: { date: today, status: { not: 'REJECTED' } },
          orderBy: { timestamp: 'desc' },
          include: { user: { select: { id: true, fullName: true, employeeId: true } } },
        },
      },
      orderBy: { lcNumber: 'asc' },
    });

    const matrix = await Promise.all(
      gates.map(async (gate) => {
        const onDutyStaff = await getCurrentlyOnDutyAtGate(gate.id);
        const checkInsToday = gate.shiftAttendances.filter((a) => a.type === 'CHECK_IN');
        const checkOutsToday = gate.shiftAttendances.filter((a) => a.type === 'CHECK_OUT');

        const currentStatus = onDutyStaff.length > 0 ? 'ON_DUTY' : 'UNMANNED';

        return {
          gateId: gate.id,
          lcNumber: gate.lcNumber,
          locationName: gate.locationName,
          onDutyCount: onDutyStaff.length,
          onDutyStaff: onDutyStaff.map((s) => ({
            userId: s.userId,
            fullName: s.fullName,
            employeeId: s.employeeId,
            designation: s.designation,
            checkInTime: s.checkInTime,
            elapsedMinutes: Math.max(0, Math.round((Date.now() - new Date(s.checkInTime).getTime()) / 60000)),
            similarityScore: s.similarityScore,
            isOfflineSync: s.isOfflineSync,
          })),
          assignedGateman:
            onDutyStaff.length > 0
              ? onDutyStaff.map((s) => s.fullName).join(', ')
              : 'No Gateman ON_DUTY',
          currentStatus,
          todayCheckInsCount: checkInsToday.length,
          todayCheckOutsCount: checkOutsToday.length,
          checkInTime: onDutyStaff[0]?.checkInTime || checkInsToday[0]?.timestamp || null,
          checkOutTime: checkOutsToday[0]?.timestamp || null,
          similarityScore: onDutyStaff[0]?.similarityScore || checkInsToday[0]?.similarityScore || null,
        };
      })
    );

    return res.json({
      success: true,
      today,
      stationId,
      stations: accessibleStations,
      gateCount: gates.length,
      matrix,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to fetch station matrix' });
  }
});

// =========================================================================
// 6. FACE RE-ENROLLMENT REQUEST & APPROVAL (PWI / CPWI ONLY)
// =========================================================================

function isPwiOrCpwi(user: any): boolean {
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

/**
 * POST /api/v1/attendance/request-reenrollment
 * Submitted by Gatemen or Restkeepers when facial biometrics need re-registration.
 * Routed strictly to PWI / CPWI.
 */
router.post('/request-reenrollment', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    const { reason } = req.body;
    if (!reason || reason.trim().length < 5) {
      return res.status(400).json({ error: 'A detailed reason (e.g., facial surgery, injury, appearance change) is required' });
    }

    const existingPending = await prisma.faceReenrollmentRequest.findFirst({
      where: { userId: req.user!.id, status: 'PENDING' },
    });

    if (existingPending) {
      return res.status(400).json({ error: 'You already have a pending re-enrollment request awaiting approval' });
    }

    const request = await prisma.faceReenrollmentRequest.create({
      data: {
        userId: req.user!.id,
        reason: reason.trim(),
        status: 'PENDING',
      },
    });

    return res.json({
      success: true,
      message: 'Face re-enrollment request submitted. Awaiting PWI / Section Incharge approval.',
      request,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to submit re-enrollment request' });
  }
});

/**
 * GET /api/v1/attendance/pending-reenrollments
 * Lists all pending face re-enrollment requests awaiting PWI / CPWI review.
 * Strictly forbidden for Restkeepers and Gatemen.
 */
router.get('/pending-reenrollments', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    if (!isPwiOrCpwi(req.user)) {
      return res.status(403).json({
        error: 'Forbidden: Only PWI or CPWI can review face re-enrollment requests.',
      });
    }

    // Bug 2.4 fix: scope pending re-enrollments to reviewer's division/zone/station
    const reviewer = await prisma.user.findUnique({
      where: { id: req.user!.id },
      select: { id: true, division: true, zone: true, stationId: true },
    });
    const reenrollWhere: any = { status: 'PENDING' };
    if (!isDeveloperUser(req.user) && reviewer) {
      const userFilter: any = {};
      if (reviewer.division && reviewer.division !== 'All Divisions') {
        userFilter.division = { equals: reviewer.division, mode: 'insensitive' };
      } else if (reviewer.zone) {
        userFilter.zone = { equals: reviewer.zone, mode: 'insensitive' };
      } else if (reviewer.stationId) {
        userFilter.stationId = reviewer.stationId;
      }
      if (Object.keys(userFilter).length > 0) {
        reenrollWhere.user = userFilter;
      }
    }

    const requests = await prisma.faceReenrollmentRequest.findMany({
      where: reenrollWhere,
      include: {
        user: {
          select: {
            id: true,
            fullName: true,
            employeeId: true,
            mobile: true,
            designation: true,
            faceImageKey: true,
            station: { select: { id: true, name: true, code: true } },
            assignedGates: {
              include: { gate: { select: { id: true, lcNumber: true, locationName: true } } },
            },
          },
        },
      },
      orderBy: { createdAt: 'desc' },
    });

    return res.json({
      success: true,
      count: requests.length,
      requests,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to fetch pending re-enrollments' });
  }
});

/**
 * POST /api/v1/attendance/approve-reenrollment/:id
 * Approves or rejects face re-enrollment. Restricted strictly to PWI, CPWI, and Admin.
 */
router.post('/approve-reenrollment/:id', authenticate, async (req: AuthRequest, res: Response) => {
  try {
    if (!isPwiOrCpwi(req.user)) {
      return res.status(403).json({
        error: 'Forbidden: Only PWI or CPWI can approve or reject face re-enrollment requests.',
      });
    }

    const requestId = parseInt(req.params.id);
    const { action, notes } = req.body; // action: 'APPROVE' or 'REJECT'

    // Bug 2.4 fix: strictly require APPROVE or REJECT
    if (action !== 'APPROVE' && action !== 'REJECT') {
      return res.status(400).json({ error: 'Invalid action. Must be APPROVE or REJECT.' });
    }

    const reenrollReq = await prisma.faceReenrollmentRequest.findUnique({
      where: { id: requestId },
      include: { user: true },
    });

    if (!reenrollReq) {
      return res.status(404).json({ error: 'Re-enrollment request not found' });
    }

    if (!isDeveloperUser(req.user)) {
      const access = await verifyUserManagementAccess(req.user, reenrollReq.userId, prisma);
      if (!access.allowed) {
        return res.status(403).json({ error: access.reason || 'Forbidden: Target user is outside your jurisdiction.' });
      }
    }

    if (reenrollReq.status !== 'PENDING') {
      return res.status(400).json({ error: `Request is already ${reenrollReq.status}` });
    }

    if (action === 'REJECT') {
      const rejected = await prisma.faceReenrollmentRequest.update({
        where: { id: requestId },
        data: {
          status: 'REJECTED',
          reviewedById: req.user!.id,
          reviewedAt: new Date(),
          rejectionNotes: notes || 'Rejected by supervisor',
        },
      });
      return res.json({ success: true, message: 'Re-enrollment request rejected', request: rejected });
    }

    // Approve: purge old face from Rekognition collection and unlock user profile
    if (reenrollReq.user.faceId) {
      await deleteStaffFace(reenrollReq.user.faceId);
    }
    if (reenrollReq.user.faceImageKey) {
      await deleteFromCloudinary(reenrollReq.user.faceImageKey);
    }

    await prisma.user.update({
      where: { id: reenrollReq.userId },
      data: {
        isFaceEnrolled: false,
        faceId: null,
        faceImageKey: null,
        faceEnrolledAt: null,
        faceEnrollConfidence: null,
      },
    });

    const approved = await prisma.faceReenrollmentRequest.update({
      where: { id: requestId },
      data: {
        status: 'APPROVED',
        reviewedById: req.user!.id,
        reviewedAt: new Date(),
      },
    });

    return res.json({
      success: true,
      message: 'Re-enrollment request approved. User profile has been unlocked for re-registration.',
      request: approved,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to process re-enrollment approval' });
  }
});

// =========================================================================
// 7. ROLLING RETENTION SWEEP (Manual Trigger / Health Check)
// =========================================================================

/**
 * POST /api/v1/attendance/retention-sweep
 * Triggers a manual 24-hour rolling retention sweep to purge expired attendance photos from Cloudinary CDN.
 */
router.post('/retention-sweep', authenticate, requireAdmin, async (req: AuthRequest, res: Response) => {
  try {
    const hours = req.body && req.body.hours ? parseInt(req.body.hours, 10) : undefined;
    const sweepResult = await runAttendanceRetentionSweep(hours);
    return res.json({
      success: true,
      message: 'Attendance photo retention sweep completed successfully.',
      sweepResult,
    });
  } catch (err: any) {
    return res.status(500).json({ error: err.message || 'Failed to execute retention sweep' });
  }
});

export default router;
