import { Router } from 'express';
import bcrypt from 'bcrypt';
import jwt from 'jsonwebtoken';
import { z } from 'zod';
import multer from 'multer';
import { v2 as cloudinary } from 'cloudinary';
import { prisma } from '../lib/prisma';
import { authenticate, getJwtRefreshSecret, getJwtSecret } from '../middleware/auth';
import { send2FactorSmsOtp } from '../lib/twofactor';
import { dispatchNewRegistrationApproverEmails, sendEmailOtp } from '../lib/emailService';
import { getExamCompliance } from './roster';
import { extractRegistrationUserFields, checkRegistrationUniqueness } from '../lib/userExtract';
import { validateRegistrationUniqueness } from '../lib/uniqueness';
import {
  DEPARTMENTS,
  DESIGNATIONS,
  filterAllowedModulesForUser,
  getDesignationConfig,
  getDesignationsForDepartment,
  isDeveloperUser,
} from '../lib/railwayHierarchy';

const router = Router();
const upload = multer({ storage: multer.memoryStorage() });

cloudinary.config({
  cloud_name: process.env.CLOUDINARY_CLOUD_NAME,
  api_key: process.env.CLOUDINARY_API_KEY,
  api_secret: process.env.CLOUDINARY_API_SECRET
});

const loginSchema = z.object({
  identifier: z.string().min(1),
  password: z.string().min(1),
});

/**
 * Enforces multi-tier OTP rate limiting:
 * 1. 60-second resend cooldown
 * 2. Max 5 OTP requests per hour per identifier
 * 3. Max 10 OTP requests per 24 hours per identifier
 */
async function checkOtpRateLimit(
  identifier: string,
  type: 'PHONE' | 'EMAIL'
): Promise<{ allowed: boolean; message?: string }> {
  const now = new Date();
  const oneMinuteAgo = new Date(now.getTime() - 60 * 1000);
  const oneHourAgo = new Date(now.getTime() - 60 * 60 * 1000);
  const oneDayAgo = new Date(now.getTime() - 24 * 60 * 60 * 1000);

  // 1. Resend cooldown (60 seconds)
  const recentOtp = await prisma.otpVerification.findFirst({
    where: {
      identifier,
      type,
      createdAt: { gte: oneMinuteAgo },
    },
    orderBy: { createdAt: 'desc' },
  });
  if (recentOtp) {
    const elapsedSec = Math.floor((now.getTime() - recentOtp.createdAt.getTime()) / 1000);
    const waitSec = Math.max(1, 60 - elapsedSec);
    return {
      allowed: false,
      message: `Please wait ${waitSec} seconds before requesting another OTP.`,
    };
  }

  // 2. Hourly limit (max 5 OTPs per hour)
  const hourlyCount = await prisma.otpVerification.count({
    where: {
      identifier,
      type,
      createdAt: { gte: oneHourAgo },
    },
  });
  if (hourlyCount >= 5) {
    return {
      allowed: false,
      message: 'Hourly OTP limit reached (5 requests/hour). Please try again after 1 hour.',
    };
  }

  // 3. Daily limit (max 10 OTPs per day)
  const dailyCount = await prisma.otpVerification.count({
    where: {
      identifier,
      type,
      createdAt: { gte: oneDayAgo },
    },
  });
  if (dailyCount >= 10) {
    return {
      allowed: false,
      message: 'Daily OTP limit reached (10 requests/day). Please try again tomorrow.',
    };
  }

  return { allowed: true };
}

router.get('/installed-hierarchy', async (req, res, next) => {
  try {
    const gates = await prisma.lCGate.findMany({
      select: {
        id: true,
        lcNumber: true,
        name: true,
        locationName: true,
        zone: true,
        division: true,
        stationId: true,
        station: {
          select: {
            id: true,
            code: true,
            name: true,
            division: true,
            zone: true,
          }
        }
      },
      orderBy: { lcNumber: 'asc' }
    });

    // Group only geographical units that have actual LC Gate installations
    const zoneMap = new Map<string, Map<string, Map<string, any>>>();

    for (const g of gates) {
      const zoneName = (g.zone || g.station?.zone || 'Unassigned Zone').trim();
      const divName = (g.division || g.station?.division || 'Unassigned Division').trim();

      let divMap = zoneMap.get(zoneName);
      if (!divMap) {
        divMap = new Map();
        zoneMap.set(zoneName, divMap);
      }

      let stMap = divMap.get(divName);
      if (!stMap) {
        stMap = new Map();
        divMap.set(divName, stMap);
      }

      const stId = g.station ? g.station.id : null;
      const stKey = stId ? `station-${stId}` : `loc-${g.locationName || g.id}`;

      let stEntry = stMap.get(stKey);
      if (!stEntry) {
        stEntry = {
          id: stId,
          code: g.station ? g.station.code : 'GATE-LOC',
          name: g.station ? g.station.name : (g.locationName || g.lcNumber),
          gates: []
        };
        stMap.set(stKey, stEntry);
      }

      stEntry.gates.push({
        id: g.id,
        lcNumber: g.lcNumber,
        name: g.name || g.lcNumber,
        locationName: g.locationName,
      });
    }

    const zones = Array.from(zoneMap.entries()).map(([zoneName, divMap]) => ({
      name: zoneName,
      divisions: Array.from(divMap.entries()).map(([divName, stMap]) => ({
        name: divName,
        stations: Array.from(stMap.values())
      }))
    }));

    const departments = DEPARTMENTS.map(deptName => ({
      name: deptName,
      designations: getDesignationsForDepartment(deptName).map(d => ({
        name: d.name,
        seniority: d.seniority,
        level: d.level,
        maxGates: d.maxGates,
        immediateSuperior: d.immediateSuperior,
        description: d.description,
      }))
    }));

    res.json({ zones, departments });
  } catch (err) {
    next(err);
  }
});

router.post('/check-availability', async (req, res, next) => {
  try {
    const { email, mobile, employeeId, formId } = req.body;
    let schemaStr: string | null = null;
    const parsedFormId = formId ? parseInt(String(formId), 10) : NaN;
    let form = !isNaN(parsedFormId)
      ? await prisma.registrationForm.findUnique({ where: { id: parsedFormId } })
      : null;
    if (!form || form.status !== 'LIVE') {
      form = await prisma.registrationForm.findFirst({
        where: { status: 'LIVE' },
        orderBy: { version: 'desc' },
      });
    }
    if (form) schemaStr = form.schema;
    const result = await checkRegistrationUniqueness({ email, mobile, employeeId }, undefined, schemaStr);
    res.json({
      available: !result.hasConflict,
      ...result
    });
  } catch (err) {
    next(err);
  }
});

const registerOtpSendSchema = z.object({
  mobile: z.string().min(1),
});

// Registration: Send OTP to verify new user's phone number using approved DLT template (MIRTHA)
router.post('/register/otp/send', async (req, res, next) => {
  try {
    const { mobile } = registerOtpSendSchema.parse(req.body);
    const cleanDigits = mobile.replace(/\D/g, '').slice(-10);
    const indianPhoneRegex = /^[6-9]\d{9}$/;
    if (!indianPhoneRegex.test(cleanDigits)) {
      return res.status(400).json({
        error: 'Please enter a valid 10-digit Indian mobile number starting with 6, 7, 8, or 9.'
      });
    }

    // 1. Check if an active user already has this mobile number
    const existingUser = await prisma.user.findFirst({
      where: { mobile: cleanDigits }
    });
    if (existingUser) {
      return res.status(409).json({
        error: 'An account is already registered with this mobile number. Please log in directly.'
      });
    }

    // 2. Check if an active pending or escalated registration request already exists
    const pendingMatch = await findMatchingRegistrationRequest(cleanDigits);
    if (pendingMatch && (pendingMatch.req.status === 'PENDING' || pendingMatch.req.status === 'ESCALATED')) {
      return res.status(409).json({
        error: 'A registration request with this mobile number has already been submitted and is pending supervisor approval.'
      });
    }

    // 2.5 Multi-tier rate limit check (60s cooldown, 5/hr, 10/day)
    const rateCheck = await checkOtpRateLimit(cleanDigits, 'PHONE');
    if (!rateCheck.allowed) {
      return res.status(429).json({ error: rateCheck.message });
    }

    // 3. Generate 6-digit OTP & 10-minute expiry
    const otp = Math.floor(100000 + Math.random() * 900000).toString();
    const expiresAt = new Date(Date.now() + 10 * 60 * 1000);

    // 4. Dispatch SMS via 2Factor TSMS using approved DLT template (MIRTHA)
    const smsResult = await send2FactorSmsOtp(cleanDigits, otp);
    if (!smsResult.success) {
      return res.status(502).json({
        error: `Failed to deliver SMS OTP via 2Factor.in: ${smsResult.details || 'Gateway error'}. Please check your phone number.`
      });
    }

    // 5. Store OTP in database (clean older records past 24h, keep recent for rate limit tracking)
    const oneDayAgo = new Date(Date.now() - 24 * 60 * 60 * 1000);
    await prisma.otpVerification.deleteMany({
      where: { identifier: cleanDigits, type: 'PHONE', createdAt: { lt: oneDayAgo } }
    }).catch(() => {});

    await prisma.otpVerification.create({
      data: {
        identifier: cleanDigits,
        type: 'PHONE',
        otp,
        expiresAt,
        verified: false,
      }
    });

    console.log(`\n=================================================`);
    console.log(`📱 [REGISTRATION OTP DISPATCH] (DLT SMS)`);
    console.log(`📞 Recipient: +91******${cleanDigits.slice(-4)}`);
    console.log(`⏱️  Valid for: 10 minutes`);
    console.log(`=================================================\n`);

    res.json({
      success: true,
      message: 'OTP has been dispatched to your mobile number as an SMS text message.',
      expiresInSeconds: 600
    });
  } catch (error) {
    next(error);
  }
});

const registerOtpVerifySchema = z.object({
  mobile: z.string().min(1),
  otp: z.string().length(6),
});

// Registration: Verify submitted OTP for mobile number
router.post('/register/otp/verify', async (req, res, next) => {
  try {
    const { mobile, otp } = registerOtpVerifySchema.parse(req.body);
    const cleanDigits = mobile.replace(/\D/g, '').slice(-10);

    const record = await prisma.otpVerification.findFirst({
      where: {
        identifier: cleanDigits,
        type: 'PHONE',
        verified: false,
        expiresAt: { gt: new Date() }
      },
      orderBy: { createdAt: 'desc' }
    });

    if (!record) {
      return res.status(400).json({
        error: 'No active OTP found or code has expired. Please request a new OTP.'
      });
    }

    if (record.otp !== otp.trim()) {
      const newAttempts = (record.failedAttempts || 0) + 1;
      if (newAttempts >= 3) {
        // Invalidate OTP immediately
        await prisma.otpVerification.update({
          where: { id: record.id },
          data: {
            failedAttempts: newAttempts,
            expiresAt: new Date(Date.now() - 1000), // Expire now
          }
        });
        return res.status(400).json({
          error: 'Maximum 3 incorrect attempts reached. This OTP has been invalidated. Please request a new OTP.'
        });
      } else {
        await prisma.otpVerification.update({
          where: { id: record.id },
          data: { failedAttempts: newAttempts }
        });
        const remaining = 3 - newAttempts;
        return res.status(400).json({
          error: `Incorrect OTP. ${remaining} attempt${remaining === 1 ? '' : 's'} remaining.`
        });
      }
    }

    await prisma.otpVerification.update({
      where: { id: record.id },
      data: { verified: true }
    });

    res.json({
      success: true,
      verified: true,
      message: 'Mobile number verified successfully!'
    });
  } catch (error) {
    next(error);
  }
});

router.post('/register', upload.any(), async (req, res, next) => {
  try {
    let parsedData: any;
    let requestedRoleId: number = -1;
    let formId: number;

    // Support both application/json and multipart/form-data
    if (req.is('multipart/form-data')) {
      parsedData = JSON.parse(req.body.data);
      requestedRoleId = req.body.roleId ? parseInt(req.body.roleId) : (req.body.requestedRoleId ? parseInt(req.body.requestedRoleId) : -1);
      formId = parseInt(req.body.formId);
    } else {
      parsedData = req.body.data;
      requestedRoleId = req.body.requestedRoleId ? parseInt(req.body.requestedRoleId) : (req.body.roleId ? parseInt(req.body.roleId) : -1);
      formId = req.body.formId;
    }

    if (requestedRoleId === -1 && parsedData && typeof parsedData === 'object') {
      if (parsedData.roleId !== undefined && parsedData.roleId !== null) {
        requestedRoleId = parseInt(parsedData.roleId);
      } else if (parsedData.requestedRoleId !== undefined && parsedData.requestedRoleId !== null) {
        requestedRoleId = parseInt(parsedData.requestedRoleId);
      }
    }

    // Verify form is LIVE (Bug 2.1 fix: fall back to current LIVE form if client sent a stale/archived formId)
    let form = formId ? await prisma.registrationForm.findUnique({ where: { id: formId } }) : null;
    if (!form || form.status !== 'LIVE') {
      form = await prisma.registrationForm.findFirst({
        where: { status: 'LIVE' },
        orderBy: { version: 'desc' },
      });
    }
    if (!form || form.status !== 'LIVE') {
      return res.status(400).json({ error: 'Invalid or inactive registration form' });
    }

    // Verify Uniqueness Constraints (Primary identity fields & builder-specified unique fields)
    const uniquenessResult = await validateRegistrationUniqueness(form.schema, parsedData);
    if (!uniquenessResult.isValid) {
      const firstConflict = uniquenessResult.conflicts?.[0];
      return res.status(409).json({
        error: uniquenessResult.error,
        conflicts: uniquenessResult.conflicts,
        conflictType: firstConflict?.field,
        conflictSource: firstConflict?.source === 'PENDING_REQUEST' ? 'pending_request' : 'active_user'
      });
    }

    // Additional check with normalized extraction against existing users & pending requests
    const extractedFields = extractRegistrationUserFields(parsedData, form.schema);
    const uniquenessCheck = await checkRegistrationUniqueness(extractedFields, undefined, form.schema);
    if (uniquenessCheck.hasConflict) {
      return res.status(409).json({
        error: uniquenessCheck.errorMessage || 'A user with matching credentials already exists.',
        conflictType: uniquenessCheck.conflictType,
        conflictSource: uniquenessCheck.conflictSource
      });
    }

    // Upload files to Cloudinary with safe base64 fallback
    let idCardUploadedUrl = parsedData.idCard || parsedData.idCardUrl || null;
    let pmeCertificateUploadedUrl = parsedData.pmeCertificatePhotoUrl || parsedData.pmeCertificatePhoto || parsedData.pmeCertificate || null;
    let rcCertificateUploadedUrl = parsedData.rcCertificatePhotoUrl || parsedData.rcCertificatePhoto || parsedData.rcCertificate || null;

    if (req.files && Array.isArray(req.files)) {
      for (const file of req.files) {
        let fileUrl = '';
        if (process.env.CLOUDINARY_API_KEY && process.env.CLOUDINARY_CLOUD_NAME) {
          try {
            fileUrl = await new Promise<string>((resolve, reject) => {
              const stream = cloudinary.uploader.upload_stream(
                { folder: 'lc-platform-registration' },
                (error, result) => {
                  if (error) reject(error);
                  else resolve(result!.secure_url);
                }
              );
              stream.end(file.buffer);
            });
          } catch (uploadErr) {
            console.warn('Cloudinary upload failed, falling back to data URL:', uploadErr);
            fileUrl = `data:${file.mimetype};base64,${file.buffer.toString('base64')}`;
          }
        } else {
          fileUrl = `data:${file.mimetype};base64,${file.buffer.toString('base64')}`;
        }
        parsedData[file.fieldname] = fileUrl;
        if (file.fieldname === 'idCard' || file.fieldname === 'idCardUrl' || file.fieldname === 'identityCard') {
          idCardUploadedUrl = fileUrl;
        } else if (file.fieldname === 'pmeCertificate' || file.fieldname === 'pmeCertificatePhoto' || file.fieldname === 'pmeCertificatePhotoUrl') {
          pmeCertificateUploadedUrl = fileUrl;
        } else if (file.fieldname === 'rcCertificate' || file.fieldname === 'rcCertificatePhoto' || file.fieldname === 'rcCertificatePhotoUrl') {
          rcCertificateUploadedUrl = fileUrl;
        }
      }
    }

    // Extract railway organization fields
    const department = (parsedData.department || req.body.department || '').trim();
    const designation = (parsedData.designation || req.body.designation || '').trim();
    const zone = (parsedData.zone || req.body.zone || '').trim();
    const division = (parsedData.division || req.body.division || '').trim();
    const stationIdRaw = parsedData.stationId !== undefined ? parsedData.stationId : req.body.stationId;
    let stationId = (stationIdRaw !== null && stationIdRaw !== undefined && stationIdRaw !== '') ? parseInt(stationIdRaw, 10) : null;
    
    let gateIds: number[] = [];
    if (parsedData.gateIds) {
      gateIds = Array.isArray(parsedData.gateIds)
        ? parsedData.gateIds.map((id: any) => parseInt(id, 10)).filter((n: number) => !isNaN(n))
        : [parseInt(parsedData.gateIds, 10)].filter((n: number) => !isNaN(n));
    } else if (req.body.gateIds) {
      let rawGateIds: any = req.body.gateIds;
      if (typeof rawGateIds === 'string' && rawGateIds.trim().startsWith('[')) {
        try { rawGateIds = JSON.parse(rawGateIds); } catch (_) {}
      } else if (typeof rawGateIds === 'string' && rawGateIds.includes(',')) {
        rawGateIds = rawGateIds.split(',');
      }
      gateIds = Array.isArray(rawGateIds)
        ? rawGateIds.map((id: any) => parseInt(String(id).trim(), 10)).filter((n: number) => !isNaN(n))
        : [parseInt(String(rawGateIds).trim(), 10)].filter((n: number) => !isNaN(n));
    }

    const declarationConfirmed = Boolean(parsedData.declarationConfirmed ?? req.body.declarationConfirmed ?? false);

    // Validate Official Railway Department & Designation
    const desigCfg = getDesignationConfig(designation);
    if (designation && !desigCfg) {
      return res.status(400).json({ error: `Invalid railway designation "${designation}". Please select an official designation.` });
    }

    if (desigCfg) {
      if (department && department.toLowerCase() !== desigCfg.department.toLowerCase()) {
        return res.status(400).json({ error: `Designation "${designation}" belongs to ${desigCfg.department} department, not ${department}.` });
      }

      // Resolve stationId from first gate if gateIds provided
      if (!stationId && Array.isArray(gateIds) && gateIds.length > 0) {
        const firstGate = await prisma.lCGate.findUnique({
          where: { id: gateIds[0] },
          select: { stationId: true }
        });
        if (firstGate?.stationId) stationId = firstGate.stationId;
      }

      // Enforce station requirement for station/gate level roles
      if ((desigCfg.level === 'STATION' || desigCfg.level === 'GATE') && !stationId && (!gateIds || gateIds.length === 0)) {
        return res.status(400).json({ error: `Station selection is mandatory for ${designation}.` });
      }

      // Enforce Gateman strictly ONE gate rule (Section 4.2 & 9)
      if (desigCfg.name === 'Gateman') {
        if (!Array.isArray(gateIds) || gateIds.length !== 1) {
          return res.status(400).json({ error: 'A Gateman must be assigned to exactly ONE Level Crossing Gate.' });
        }
      }

      // Enforce Restkeeper multiple gates requirement
      if (desigCfg.name === 'Restkeeper') {
        if (!Array.isArray(gateIds) || gateIds.length === 0) {
          return res.status(400).json({ error: 'At least one Level Crossing Gate must be selected for Restkeeper.' });
        }
      }

      // Enforce Station Master & Engineering Supervisor multiple/single gate requirement
      if (desigCfg.name === 'Station Master' || desigCfg.name === 'Engineering Supervisor') {
        if (!Array.isArray(gateIds) || gateIds.length === 0) {
          return res.status(400).json({ error: `At least one Level Crossing Gate under the selected station must be assigned for ${designation}.` });
        }
      }

      // Enforce mandatory security and verification declaration (Section 6)
      if (!declarationConfirmed) {
        return res.status(400).json({ error: 'You must confirm the official security declaration stating that all submitted information is accurate.' });
      }

      // Identity Document upload is optional (saved if provided)

      // Resolve matching role ID from designation
      const matchedRole = await prisma.role.findFirst({
        where: { name: desigCfg.defaultRoleName }
      });
      if (matchedRole) {
        requestedRoleId = matchedRole.id;
      }
    }

    // Enforce Mobile Number verification via OTP
    const registrationMobile = (extractedFields.mobile || parsedData.mobile || '').replace(/\D/g, '').slice(-10);
    if (!registrationMobile || registrationMobile.length !== 10) {
      return res.status(400).json({ error: 'A valid 10-digit Indian mobile number is required.' });
    }

    let isMobileVerified = false;
    const verifiedOtp = await prisma.otpVerification.findFirst({
      where: {
        identifier: registrationMobile,
        type: 'PHONE',
        verified: true,
        createdAt: { gt: new Date(Date.now() - 30 * 60 * 1000) }
      },
      orderBy: { createdAt: 'desc' }
    });

    if (verifiedOtp) {
      isMobileVerified = true;
    } else if (parsedData.otp) {
      // In case OTP was submitted along with the registration form
      const pendingRecord = await prisma.otpVerification.findFirst({
        where: {
          identifier: registrationMobile,
          type: 'PHONE',
          verified: false,
          expiresAt: { gt: new Date() }
        },
        orderBy: { createdAt: 'desc' }
      });

      if (pendingRecord && pendingRecord.otp === String(parsedData.otp).trim()) {
        await prisma.otpVerification.update({
          where: { id: pendingRecord.id },
          data: { verified: true }
        });
        isMobileVerified = true;
      }
    }

    if (!isMobileVerified) {
      return res.status(400).json({
        error: 'Mobile number verification is required. Please verify your mobile number with OTP before submitting registration.'
      });
    }

    // Hash password if it exists in data
    let dataToStore = { ...parsedData };
    if (dataToStore.password) {
      dataToStore.password = await bcrypt.hash(dataToStore.password, 10);
    }

    // Parse PME & RC medical and training qualifications
    let pmeDate: Date | null = null;
    let pmeExpiryDate: Date | null = null;
    let pmeCertificateNo: string | null = null;
    let rcDate: Date | null = null;
    let rcExpiryDate: Date | null = null;
    let rcInstitute: string | null = null;

    const rawPmeDate = parsedData.pmeDate || req.body.pmeDate;
    if (rawPmeDate) {
      const parsed = new Date(rawPmeDate);
      if (!isNaN(parsed.getTime())) {
        pmeDate = parsed;
        const exp = new Date(parsed);
        exp.setFullYear(exp.getFullYear() + 4); // Railway PME valid for 4 years
        pmeExpiryDate = exp;
      }
    }
    const rawPmeCert = parsedData.pmeCertificateNo || req.body.pmeCertificateNo;
    if (rawPmeCert) {
      pmeCertificateNo = String(rawPmeCert).trim();
    }

    const rawRcDate = parsedData.rcDate || req.body.rcDate;
    if (rawRcDate) {
      const parsed = new Date(rawRcDate);
      if (!isNaN(parsed.getTime())) {
        rcDate = parsed;
        const exp = new Date(parsed);
        exp.setFullYear(exp.getFullYear() + 2); // Railway Refresher Course valid for 2 years
        rcExpiryDate = exp;
      }
    }
    const rawRcInst = parsedData.rcInstitute || req.body.rcInstitute;
    if (rawRcInst) {
      rcInstitute = String(rawRcInst).trim();
    }

    const request = await prisma.registrationRequest.create({
      data: {
        formId: form.id,
        data: JSON.stringify(dataToStore),
        requestedRoleId: requestedRoleId !== -1 ? requestedRoleId : null,
        department: department || (desigCfg ? desigCfg.department : null),
        designation: desigCfg ? desigCfg.name : designation || null,
        zone: zone || null,
        division: division || null,
        stationId: stationId || null,
        gateIds: gateIds,
        idCardUrl: idCardUploadedUrl || null,
        declarationConfirmed: declarationConfirmed,
        pmeDate,
        pmeExpiryDate,
        pmeCertificateNo,
        pmeCertificatePhotoUrl: pmeCertificateUploadedUrl || null,
        rcDate,
        rcExpiryDate,
        rcInstitute,
        rcCertificatePhotoUrl: rcCertificateUploadedUrl || null,
        status: 'PENDING'
      }
    });

    const applicantName = (extractedFields.fullName || parsedData.fullName || parsedData.name || 'New Applicant').toString().trim();
    const requestedRole = (request.designation || parsedData.roleName || parsedData.role || 'Railway Official').toString().trim();
    dispatchNewRegistrationApproverEmails({
      request,
      applicantName,
      requestedRole,
      department: request.department,
      zone: request.zone,
      division: request.division,
    }).catch((err) => console.error('⚠️ [REGISTRATION APPROVER EMAIL] Failed:', err?.message || err));

    res.status(201).json({ message: 'Registration submitted, pending approval.', requestId: request.id });
  } catch (error) {
    next(error);
  }
});

router.get('/registration-form', async (req, res, next) => {
  try {
    let form = await prisma.registrationForm.findFirst({
      where: { status: 'LIVE' }
    });
    
    if (!form) {
      const defaultSchema = {
        fields: [
          { id: '1', type: 'text', name: 'fullName', label: 'Full Name', required: true, placeholder: 'Enter your full name' },
          { id: '2', type: 'phone', name: 'mobile', label: 'Mobile Number', required: true, unique: true, placeholder: '10-digit mobile number' },
          { id: '3', type: 'email', name: 'email', label: 'Email Address', required: true, unique: true, placeholder: 'name@example.com' },
          { id: '4', type: 'text', name: 'employeeId', label: 'Employee ID', required: true, unique: true, placeholder: 'e.g. EMP-101' },
          { id: '5', type: 'text', name: 'department', label: 'Department', required: true, placeholder: 'e.g. Engineering' },
          { id: '6', type: 'password', name: 'password', label: 'Password', required: true, placeholder: 'Create a password' }
        ],
        allowRoles: true
      };

      form = await prisma.registrationForm.create({
        data: {
          name: 'Standard Registration Form',
          schema: JSON.stringify(defaultSchema),
          status: 'LIVE',
          version: 1
        }
      });
    }
    
    let hasEmailField = true;
    let hasPhoneField = true;
    try {
      const parsed = JSON.parse(form.schema);
      const fieldsList = Array.isArray(parsed) ? parsed : (parsed.fields || []);
      const fieldTypes = fieldsList.map((f: any) => f.type);
      hasEmailField = fieldTypes.includes('email');
      hasPhoneField = fieldTypes.includes('phone');
    } catch {}

    const roles = await prisma.role.findMany({
      where: { name: { not: 'Developer' } } // Don't allow registering as Developer
    });
    
    res.json({ form, roles, hasEmailField, hasPhoneField });
  } catch (error) {
    console.warn('Database temporarily unreachable for registration form, returning standard form fallback:', error);
    const defaultSchema = {
      fields: [
        { id: '1', type: 'text', name: 'fullName', label: 'Full Name', required: true, placeholder: 'Enter your full name' },
        { id: '2', type: 'phone', name: 'mobile', label: 'Mobile Number', required: true, unique: true, placeholder: '10-digit mobile number' },
        { id: '3', type: 'email', name: 'email', label: 'Email Address', required: true, unique: true, placeholder: 'name@example.com' },
        { id: '4', type: 'text', name: 'employeeId', label: 'Employee ID', required: true, unique: true, placeholder: 'e.g. EMP-101' },
        { id: '5', type: 'text', name: 'department', label: 'Department', required: true, placeholder: 'e.g. Engineering' },
        { id: '6', type: 'password', name: 'password', label: 'Password', required: true, placeholder: 'Create a password' }
      ],
      allowRoles: true
    };
    const defaultRoles = [
      { id: 2, name: 'Zone Officer' },
      { id: 3, name: 'Division Officer' },
      { id: 4, name: 'Section / Station Master' },
      { id: 5, name: 'Gatesman' }
    ];
    res.json({
      form: { id: 1, name: 'Standard Registration Form', schema: JSON.stringify(defaultSchema), status: 'LIVE' },
      roles: defaultRoles,
      hasEmailField: true,
      hasPhoneField: true
    });
  }
});

async function findMatchingRegistrationRequest(identifier: string) {
  const cleanId = identifier.trim().toLowerCase();
  const digitsOnly = identifier.replace(/\D/g, '').slice(-10);

  const requests = await prisma.registrationRequest.findMany({
    where: {
      status: { in: ['PENDING', 'ESCALATED'] }
    },
    orderBy: { createdAt: 'desc' }
  });

  for (const req of requests) {
    if (!req.data) continue;
    try {
      const pData = JSON.parse(req.data);
      const email = (pData.email || '').trim().toLowerCase();
      const mobile = (pData.mobile || '').replace(/\D/g, '').slice(-10);
      const employeeId = (pData.employeeId || '').trim().toLowerCase();

      if (
        (email && email === cleanId) ||
        (digitsOnly && digitsOnly.length === 10 && mobile === digitsOnly) ||
        (employeeId && employeeId === cleanId)
      ) {
        return { req, pData };
      }
    } catch {}
  }
  return null;
}

async function createSession(user: any) {
  const secret = getJwtSecret();
  const refreshSecret = getJwtRefreshSecret();
  
  const tokenExpiresIn = (process.env.JWT_EXPIRES_IN || '90d') as any;
  const refreshExpiresIn = (process.env.JWT_REFRESH_EXPIRES_IN || '180d') as any;

  const token = jwt.sign({ userId: user.id }, secret, { expiresIn: tokenExpiresIn });
  const refreshToken = jwt.sign({ userId: user.id }, refreshSecret, { expiresIn: refreshExpiresIn });

  const refreshDays = parseInt((process.env.JWT_REFRESH_EXPIRES_IN || '180').replace(/\D/g, ''), 10) || 180;
  const expiresAt = new Date(Date.now() + refreshDays * 24 * 60 * 60 * 1000);
  await prisma.refreshToken.create({
    data: {
      token: refreshToken,
      userId: user.id,
      expiresAt,
    },
  });

  let allowedModules = filterAllowedModulesForUser(
    user,
    user.role?.roleModules?.map((rm: any) => rm.module?.slug) || []
  );
  if (isDeveloperUser(user)) {
    const allModules = await prisma.module.findMany();
    allowedModules = allModules.map((m: any) => m.slug);
  }

  return {
    token,
    refreshToken,
    user: {
      id: user.id,
      fullName: user.fullName,
      email: user.email,
      mobile: user.mobile,
      employeeId: user.employeeId,
      department: user.department,
      designation: user.designation || user.role?.name || null,
      roleId: user.roleId ?? null,
      role: user.role?.name,
      zone: user.zone || null,
      division: user.division || null,
      stationId: user.stationId ?? null,
      metadata: user.metadata,
      createdAt: user.createdAt,
      mustChangePassword: user.mustChangePassword,
      allowedModules
    }
  };
}

router.post('/login', async (req, res, next) => {
  try {
    const data = loginSchema.parse(req.body);

    const cleanIdentifier = data.identifier.trim();

    const user = await prisma.user.findFirst({
      where: {
        OR: [
          { email: { equals: cleanIdentifier, mode: 'insensitive' } },
          { mobile: cleanIdentifier },
          { employeeId: { equals: cleanIdentifier, mode: 'insensitive' } },
        ],
      },
      include: { 
        role: {
          include: {
            roleModules: {
              include: { module: true }
            }
          }
        } 
      },
    });

    if (!user) {
      const pendingMatch = await findMatchingRegistrationRequest(cleanIdentifier);
      if (pendingMatch) {
        const { req: matchReq, pData } = pendingMatch;
        if (matchReq.status === 'PENDING' || matchReq.status === 'ESCALATED') {
          return res.status(403).json({
            error: 'Your account registration is currently pending supervisor approval. You will be able to log in once your application is reviewed and approved.',
            registrationPending: true,
            requestId: matchReq.id,
            status: matchReq.status,
            applicantName: pData.fullName || 'Applicant'
          });
        }
      }
      return res.status(401).json({ error: 'Invalid credentials. If you are a new applicant, please register first.' });
    }

    if (user.status === 'PENDING') {
      return res.status(403).json({
        error: 'Your account registration is currently pending supervisor approval. You will be able to log in once approved.',
        registrationPending: true
      });
    }

    if (user.status === 'REJECTED') {
      return res.status(403).json({ error: `Account rejected. Reason: ${user.rejectionReason || 'None given'}` });
    }

    if (user.status === 'DEACTIVATED') {
      return res.status(403).json({ error: 'Account deactivated' });
    }

    if (user.lockoutUntil && user.lockoutUntil > new Date()) {
      return res.status(403).json({ error: 'Account locked out after repeated failures' });
    }

    const validPassword = await bcrypt.compare(data.password, user.passwordHash);

    if (!validPassword) {
      const attempts = user.failedLoginAttempts + 1;
      const MAX_ATTEMPTS = 7;
      let lockoutUntil = null;
      if (attempts >= MAX_ATTEMPTS) {
        lockoutUntil = new Date(Date.now() + 15 * 60 * 1000); // 15 minutes lockout
      }
      
      await prisma.user.update({
        where: { id: user.id },
        data: { failedLoginAttempts: attempts, lockoutUntil },
      });

      if (lockoutUntil) {
        return res.status(403).json({
          error: 'Account locked out after repeated failures. Please try again after 15 minutes.'
        });
      }

      const remaining = Math.max(0, MAX_ATTEMPTS - attempts);
      return res.status(401).json({
        error: `Invalid credentials. ${remaining} attempt${remaining === 1 ? '' : 's'} remaining before account lockout.`
      });
    }

    await prisma.user.update({
      where: { id: user.id },
      data: { failedLoginAttempts: 0, lockoutUntil: null },
    });

    const session = await createSession(user);
    res.json(session);
  } catch (error) {
    next(error);
  }
});

const sendOtpSchema = z.object({
  type: z.enum(['email', 'phone']),
  identifier: z.string().min(1),
});

// Send OTP for Login / Forgot Password
router.post('/otp/send', async (req, res, next) => {
  try {
    const { type, identifier } = sendOtpSchema.parse(req.body);
    const cleanId = identifier.trim();

    // Validation
    if (type === 'email') {
      const emailRegex = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
      if (!emailRegex.test(cleanId)) {
        return res.status(400).json({ error: 'Please enter a valid email address with @ and domain.' });
      }
    } else {
      const digitsOnly = cleanId.replace(/\D/g, '');
      const indianPhoneRegex = /^[6-9]\d{9}$/;
      if (!indianPhoneRegex.test(digitsOnly)) {
        return res.status(400).json({ error: 'Please enter a valid 10-digit Indian mobile number starting with 6, 7, 8, or 9.' });
      }
    }

    let user: any = null;
    if (type === 'email') {
      user = await prisma.user.findFirst({
        where: { email: { equals: cleanId, mode: 'insensitive' } }
      });

      if (!user) {
        const pendingMatch = await findMatchingRegistrationRequest(cleanId);
        if (pendingMatch && (pendingMatch.req.status === 'PENDING' || pendingMatch.req.status === 'ESCALATED')) {
          return res.status(403).json({
            error: 'Your registration is currently pending supervisor approval. You will be able to log in once approved.',
            registrationPending: true
          });
        }

        return res.status(404).json({
          error: 'No account found with this email address.',
          suggestAlternative: 'phone',
          suggestionMessage: 'If you registered with your mobile number, try logging in using Phone Number OTP.'
        });
      }

      if (user.email.startsWith('temp-') || user.email.includes('@example.com')) {
        return res.status(400).json({
          error: 'No verified email address is associated with this account.',
          suggestAlternative: 'phone',
          suggestionMessage: 'This account was registered using a mobile number. Please switch to Phone OTP to log in.'
        });
      }
    } else {
      const digitsOnly = cleanId.replace(/\D/g, '');
      user = await prisma.user.findFirst({
        where: { mobile: digitsOnly }
      });

      if (!user) {
        const pendingMatch = await findMatchingRegistrationRequest(digitsOnly);
        if (pendingMatch && (pendingMatch.req.status === 'PENDING' || pendingMatch.req.status === 'ESCALATED')) {
          return res.status(403).json({
            error: 'Your registration is currently pending supervisor approval. You will be able to log in once approved.',
            registrationPending: true
          });
        }

        return res.status(404).json({
          error: 'No account found with this mobile number.',
          suggestAlternative: 'email',
          suggestionMessage: 'If you registered with your email address, try logging in using Email OTP.'
        });
      }
    }

    if (user.status === 'PENDING') {
      return res.status(403).json({
        error: 'Your account is pending supervisor approval.',
        registrationPending: true
      });
    }
    if (user.status === 'REJECTED') {
      return res.status(403).json({ error: `Account has been rejected. Reason: ${user.rejectionReason || 'None'}` });
    }
    if (user.status === 'DEACTIVATED') {
      return res.status(403).json({ error: 'Account is deactivated. Please contact your administrator.' });
    }

    const targetIdentifier = type === 'email' ? cleanId.toLowerCase() : cleanId.replace(/\D/g, '');
    const otpType = (type === 'email' ? 'EMAIL' : 'PHONE') as 'EMAIL' | 'PHONE';

    // Multi-tier rate limit check (60s cooldown, 5/hr, 10/day)
    const rateCheck = await checkOtpRateLimit(targetIdentifier, otpType);
    if (!rateCheck.allowed) {
      return res.status(429).json({ error: rateCheck.message });
    }

    let otp = Math.floor(100000 + Math.random() * 900000).toString();
    const expiresAt = new Date(Date.now() + 10 * 60 * 1000); // 10 minutes

    // For Phone OTP: Dispatch SMS text message via 2Factor TSMS using approved DLT template (MIRTHA)
    if (type === 'phone') {
      const smsResult = await send2FactorSmsOtp(targetIdentifier, otp);
      if (!smsResult.success) {
        return res.status(502).json({
          error: `Failed to deliver SMS text via 2Factor.in: ${smsResult.details || 'Gateway error'}. Please check your phone number and 2Factor account credits.`
        });
      }
    } else if (type === 'email') {
      const emailResult = await sendEmailOtp(targetIdentifier, otp, user?.fullName);
      if (!emailResult.success) {
        return res.status(502).json({
          error: emailResult.error || 'Failed to dispatch email verification OTP.'
        });
      }
    }

    // Clean older than 24h, preserve recent rows for rate limiting
    const oneDayAgo = new Date(Date.now() - 24 * 60 * 60 * 1000);
    await prisma.otpVerification.deleteMany({
      where: { identifier: targetIdentifier, type: otpType, createdAt: { lt: oneDayAgo } }
    }).catch(() => {});

    await prisma.otpVerification.create({
      data: {
        identifier: targetIdentifier,
        type: otpType,
        otp,
        expiresAt,
        verified: false,
      }
    });

    const maskedRecipient = targetIdentifier.includes('@')
      ? `${targetIdentifier.slice(0, 2)}***@${targetIdentifier.split('@')[1]}`
      : `******${targetIdentifier.slice(-4)}`;
    console.log(`\n=================================================`);
    console.log(`🔐 [OTP DISPATCH] Method: ${type.toUpperCase()}`);
    console.log(`📱 Recipient: ${maskedRecipient}`);
    console.log(`⏱️  Valid for: 10 minutes`);
    console.log(`=================================================\n`);

    res.json({
      success: true,
      message: type === 'phone'
        ? `OTP has been sent to your registered mobile number as an SMS text message.`
        : `OTP has been sent to your registered email address.`,
      expiresInSeconds: 600
    });
  } catch (error) {
    next(error);
  }
});

const verifyOtpSchema = z.object({
  type: z.enum(['email', 'phone']),
  identifier: z.string().min(1),
  otp: z.string().length(6),
  newPassword: z.string().min(6).optional(),
});

// Verify OTP & Login (with optional password reset)
router.post('/otp/verify', async (req, res, next) => {
  try {
    const { type, identifier, otp, newPassword } = verifyOtpSchema.parse(req.body);
    const targetIdentifier = type === 'email' ? identifier.trim().toLowerCase() : identifier.replace(/\D/g, '');

    const record = await prisma.otpVerification.findFirst({
      where: {
        identifier: targetIdentifier,
        type: type.toUpperCase(),
        verified: false,
        expiresAt: { gt: new Date() }
      },
      orderBy: { createdAt: 'desc' }
    });

    if (!record) {
      return res.status(400).json({
        error: 'No active OTP found or code has expired. Please request a new OTP.'
      });
    }

    if (record.otp !== otp.trim()) {
      const newAttempts = (record.failedAttempts || 0) + 1;
      if (newAttempts >= 3) {
        // Invalidate OTP immediately
        await prisma.otpVerification.update({
          where: { id: record.id },
          data: {
            failedAttempts: newAttempts,
            expiresAt: new Date(Date.now() - 1000), // Expire now
          }
        });
        return res.status(400).json({
          error: 'Maximum 3 incorrect attempts reached. This OTP has been invalidated. Please request a new OTP.'
        });
      } else {
        await prisma.otpVerification.update({
          where: { id: record.id },
          data: { failedAttempts: newAttempts }
        });
        const remaining = 3 - newAttempts;
        return res.status(400).json({
          error: `Incorrect OTP. ${remaining} attempt${remaining === 1 ? '' : 's'} remaining.`
        });
      }
    }

    await prisma.otpVerification.update({
      where: { id: record.id },
      data: { verified: true }
    });

    const user = await prisma.user.findFirst({
      where: type === 'email'
        ? { email: { equals: targetIdentifier, mode: 'insensitive' } }
        : { mobile: targetIdentifier },
      include: {
        role: {
          include: {
            roleModules: {
              include: { module: true }
            }
          }
        }
      }
    });

    if (!user) {
      return res.status(404).json({ error: 'User account not found.' });
    }

    // Bug 2.5 fix: enforce account status and lockout checks before issuing tokens
    if (user.status !== 'APPROVED') {
      return res.status(403).json({
        error: user.status === 'DEACTIVATED'
          ? 'Your account has been deactivated. Contact your division administrator.'
          : 'Your account is not approved for login.',
      });
    }
    if (user.lockoutUntil && user.lockoutUntil > new Date()) {
      const minsLeft = Math.ceil((user.lockoutUntil.getTime() - Date.now()) / 60000);
      return res.status(423).json({
        error: `Account is temporarily locked due to failed login attempts. Try again in ${minsLeft} minute(s).`,
      });
    }

    if (newPassword && newPassword.trim().length >= 6) {
      const passwordHash = await bcrypt.hash(newPassword.trim(), 10);
      await prisma.user.update({
        where: { id: user.id },
        data: {
          passwordHash,
          mustChangePassword: false,
          failedLoginAttempts: 0,
          lockoutUntil: null
        }
      });

      await prisma.auditLog.create({
        data: {
          userId: user.id,
          action: 'PASSWORD_RESET_VIA_OTP',
          details: `Password reset via ${type.toUpperCase()} OTP`
        }
      });
    }

    const session = await createSession(user);
    res.json({
      ...session,
      message: newPassword ? 'Password reset successfully and logged in!' : 'Logged in successfully via OTP!'
    });
  } catch (error) {
    next(error);
  }
});

// Refresh Token endpoint
router.post('/refresh', async (req, res, next) => {
  try {
    const { refreshToken } = req.body;
    if (!refreshToken) {
      return res.status(400).json({ error: 'Refresh token required' });
    }

    const refreshSecret = getJwtRefreshSecret();
    let decoded: any;
    try {
      decoded = jwt.verify(refreshToken, refreshSecret);
    } catch (e) {
      return res.status(401).json({ error: 'Invalid or expired refresh token' });
    }

    const storedToken = await prisma.refreshToken.findUnique({
      where: { token: refreshToken },
      include: {
        user: {
          include: {
            role: {
              include: {
                roleModules: {
                  include: { module: true }
                }
              }
            }
          }
        }
      }
    });

    if (!storedToken || storedToken.expiresAt < new Date()) {
      if (storedToken) {
        await prisma.refreshToken.delete({ where: { id: storedToken.id } }).catch(() => {});
      }
      return res.status(401).json({ error: 'Refresh token expired or revoked' });
    }

    if (!storedToken.user || storedToken.user.status !== 'APPROVED') {
      return res.status(401).json({ error: 'User is invalid or not approved' });
    }

    // Token rotation: delete used refresh token
    await prisma.refreshToken.delete({ where: { id: storedToken.id } }).catch(() => {});

    // Create a new session
    const session = await createSession(storedToken.user);
    res.json(session);
  } catch (error) {
    next(error);
  }
});

router.post('/logout', authenticate, async (req: any, res, next) => {
  try {
    const { refreshToken } = req.body;
    if (refreshToken) {
      await prisma.refreshToken.deleteMany({
        where: { token: refreshToken, userId: req.user.id }
      });
    }
    // Bug 2.5 fix: clear fcmToken on explicit logout so old user stops receiving push notifications
    await prisma.user.update({
      where: { id: req.user.id },
      data: { fcmToken: null },
    });
    res.json({ message: 'Logged out successfully' });
  } catch (error) {
    next(error);
  }
});

const changePasswordSchema = z.object({
  currentPassword: z.string().min(1, 'Current password is required'),
  newPassword: z.string().min(6, 'New password must be at least 6 characters'),
});

// Change Password (Authenticated user changing their own password from Profile)
router.post('/change-password', authenticate, async (req: any, res, next) => {
  try {
    const parsed = changePasswordSchema.safeParse(req.body);
    if (!parsed.success) {
      return res.status(400).json({
        error: parsed.error.errors[0]?.message || 'Invalid password payload.',
      });
    }

    const { currentPassword, newPassword } = parsed.data;
    if (currentPassword === newPassword.trim()) {
      return res.status(400).json({
        error: 'New password must be different from your current password.',
      });
    }

    const user = await prisma.user.findUnique({
      where: { id: req.user.id },
      select: { id: true, passwordHash: true, status: true },
    });

    if (!user) {
      return res.status(404).json({ error: 'User account not found.' });
    }
    if (user.status !== 'APPROVED') {
      return res.status(403).json({ error: 'Account is not active.' });
    }

    const isMatch = await bcrypt.compare(currentPassword, user.passwordHash);
    if (!isMatch) {
      return res.status(400).json({ error: 'Current password is incorrect.' });
    }

    const newHash = await bcrypt.hash(newPassword.trim(), 10);
    await prisma.user.update({
      where: { id: user.id },
      data: {
        passwordHash: newHash,
        mustChangePassword: false,
      },
    });

    await prisma.auditLog.create({
      data: {
        userId: user.id,
        action: 'PASSWORD_CHANGED',
        details: 'User changed password from Profile screen',
      },
    });

    res.json({ success: true, message: 'Password updated successfully.' });
  } catch (error) {
    next(error);
  }
});

router.get('/me', authenticate, async (req: any, res, next) => {
  try {
    const user = await prisma.user.findUnique({
      where: { id: req.user.id },
      include: {
        role: {
          include: {
            roleModules: {
              include: { module: true }
            }
          }
        },
      }
    });

    if (!user) {
      return res.status(404).json({ error: 'User not found' });
    }

    let allowedModules = filterAllowedModulesForUser(
      user,
      user.role?.roleModules?.map((rm: any) => rm.module?.slug) || []
    );
    if (isDeveloperUser(user)) {
      const allModules = await prisma.module.findMany();
      allowedModules = allModules.map((m: any) => m.slug);
    }

    res.json({
      id: user.id,
      fullName: user.fullName,
      email: user.email,
      mobile: user.mobile,
      employeeId: user.employeeId,
      department: user.department,
      designation: user.designation,
      roleId: user.roleId,
      role: user.role?.name,
      zone: user.zone,
      division: user.division,
      stationId: user.stationId,
      metadata: user.metadata,
      pmeDate: user.pmeDate,
      pmeExpiryDate: user.pmeExpiryDate,
      pmeCertificateNo: user.pmeCertificateNo,
      pmeStatus: getExamCompliance(user.pmeExpiryDate),
      rcDate: user.rcDate,
      rcExpiryDate: user.rcExpiryDate,
      rcInstitute: user.rcInstitute,
      rcStatus: getExamCompliance(user.rcExpiryDate),
      createdAt: user.createdAt,
      status: user.status,
      allowedModules,
    });
  } catch (error) {
    next(error);
  }
});

const selfQualificationsSchema = z.object({
  pmeDate: z.string().trim().optional().nullable(),
  pmeExpiryDate: z.string().trim().optional().nullable(),
  pmeCertificateNo: z.string().trim().optional().nullable(),
  rcDate: z.string().trim().optional().nullable(),
  rcExpiryDate: z.string().trim().optional().nullable(),
  rcInstitute: z.string().trim().optional().nullable(),
});

function parseOptionalDate(val?: string | null): Date | null {
  if (!val || !val.trim()) return null;
  const d = new Date(val.trim());
  if (isNaN(d.getTime())) {
    throw new Error(`Invalid date format: ${val}`);
  }
  return d;
}

/**
 * PATCH /api/v1/auth/me/qualifications
 * Allows Gateman / Restkeeper to fill or update their own PME & RC details.
 */
router.patch('/me/qualifications', authenticate, async (req: any, res, next) => {
  try {
    const user = await prisma.user.findUnique({
      where: { id: req.user.id },
      include: { role: { select: { name: true } } },
    });

    if (!user) {
      return res.status(404).json({ error: 'User not found' });
    }

    const roleOrDesig = `${user.role?.name || ''} ${user.designation || ''}`.toLowerCase();
    if (!roleOrDesig.includes('gateman') && !roleOrDesig.includes('restkeeper')) {
      return res.status(403).json({ error: 'Only Gateman or Restkeeper profiles can update PME & RC qualifications.' });
    }

    const parsed = selfQualificationsSchema.parse(req.body);

    let pmeDate: Date | null = null;
    let pmeExpiryDate: Date | null = null;
    let rcDate: Date | null = null;
    let rcExpiryDate: Date | null = null;
    try {
      pmeDate = parseOptionalDate(parsed.pmeDate);
      pmeExpiryDate = parseOptionalDate(parsed.pmeExpiryDate);
      rcDate = parseOptionalDate(parsed.rcDate);
      rcExpiryDate = parseOptionalDate(parsed.rcExpiryDate);
    } catch (e: any) {
      return res.status(400).json({ error: e.message || 'Invalid date' });
    }

    if (pmeDate && pmeExpiryDate && pmeExpiryDate < pmeDate) {
      return res.status(400).json({ error: 'PME Expiry Date cannot be earlier than PME Date.' });
    }
    if (rcDate && rcExpiryDate && rcExpiryDate < rcDate) {
      return res.status(400).json({ error: 'RC Expiry Date cannot be earlier than RC Date.' });
    }

    const updated = await prisma.user.update({
      where: { id: user.id },
      data: {
        ...(parsed.pmeDate !== undefined ? { pmeDate } : {}),
        ...(parsed.pmeExpiryDate !== undefined ? { pmeExpiryDate } : {}),
        ...(parsed.pmeCertificateNo !== undefined
          ? { pmeCertificateNo: parsed.pmeCertificateNo?.trim() || null }
          : {}),
        ...(parsed.rcDate !== undefined ? { rcDate } : {}),
        ...(parsed.rcExpiryDate !== undefined ? { rcExpiryDate } : {}),
        ...(parsed.rcInstitute !== undefined
          ? { rcInstitute: parsed.rcInstitute?.trim() || null }
          : {}),
      },
      select: {
        id: true,
        pmeDate: true,
        pmeExpiryDate: true,
        pmeCertificateNo: true,
        rcDate: true,
        rcExpiryDate: true,
        rcInstitute: true,
      },
    });

    await prisma.auditLog.create({
      data: {
        userId: user.id,
        action: 'SELF_UPDATE_PME_RC',
        details: `Updated PME/RC qualifications by ${user.fullName} (${user.employeeId})`,
      },
    }).catch(() => {});

    return res.json({
      success: true,
      pmeDate: updated.pmeDate,
      pmeExpiryDate: updated.pmeExpiryDate,
      pmeCertificateNo: updated.pmeCertificateNo,
      pmeStatus: getExamCompliance(updated.pmeExpiryDate),
      rcDate: updated.rcDate,
      rcExpiryDate: updated.rcExpiryDate,
      rcInstitute: updated.rcInstitute,
      rcStatus: getExamCompliance(updated.rcExpiryDate),
    });
  } catch (error) {
    next(error);
  }
});

export default router;
