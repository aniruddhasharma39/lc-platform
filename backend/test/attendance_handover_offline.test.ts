import 'dotenv/config';
import http from 'http';
import jwt from 'jsonwebtoken';
import express from 'express';
import { prisma } from '../src/lib/prisma';
import attendanceRoutes from '../src/routes/attendance';
import reportsRoutes from '../src/routes/reports';
import { errorHandler } from '../src/middleware/error';
import { getISTDateString } from '../src/lib/timeUtils';

async function runAttendanceEndToEndTests() {
  console.log('========================================================================');
  console.log('🧪 BACKEND E2E SUITE: ROSTER-FREE ATTENDANCE, HANDOVER & OFFLINE SYNC');
  console.log('========================================================================\n');

  let passed = 0;
  let failed = 0;

  function assert(condition: boolean, title: string, details?: string) {
    if (condition) {
      console.log(`  ✅ [PASS] ${title}`);
      passed++;
    } else {
      console.error(`  ❌ [FAIL] ${title}${details ? ` -> ${details}` : ''}`);
      failed++;
      process.exitCode = 1;
    }
  }

  const app = express();
  app.use(express.json({ limit: '15mb' }));
  app.use('/api/v1/attendance', attendanceRoutes);
  app.use('/api/v1/reports', reportsRoutes);
  app.use(errorHandler);

  const server = http.createServer(app);
  await new Promise<void>((resolve) => server.listen(0, '127.0.0.1', resolve));
  const port = (server.address() as any).port;
  const baseUrl = `http://127.0.0.1:${port}/api/v1`;
  const jwtSecret = process.env.JWT_SECRET || 'fallback-dev-secret-change-in-production';

  let testStationId: number | null = null;
  let testGateId: number | null = null;
  let gatemanAId: number | null = null;
  let gatemanBId: number | null = null;
  let stationOnlyUserId: number | null = null;
  let pwiUserId: number | null = null;

  try {
    const devRole = await prisma.role.findFirst({ where: { name: { in: ['Developer', 'Admin'] } } });
    const gatemanRole = await prisma.role.findFirst({ where: { name: { in: ['Gateman', 'GATEMAN'] } } });
    const pwiRole = await prisma.role.findFirst({ where: { name: { in: ['PWI', 'CPWI', 'Developer'] } } });

    const uniq = Date.now();
    const station = await prisma.station.create({
      data: {
        code: `TST_${uniq}`,
        name: `Test Attendance Station ${uniq}`,
        division: 'TEST_DIV',
        zone: 'CR',
        latitude: 25.5941,
        longitude: 85.1376,
      },
    });
    testStationId = station.id;

    const gate = await prisma.lCGate.create({
      data: {
        lcNumber: `LC-T${String(uniq).slice(-4)}`,
        locationName: 'Test Handover Gate',
        stationId: station.id,
        division: 'TEST_DIV',
        zone: 'CR',
        latitude: 25.6000,
        longitude: 85.1400,
      },
    });
    testGateId = gate.id;

    let userIdx = 1;
    const makeUser = async (suffix: string, opts: { roleId?: number; assignGate: boolean; designation: string }) => {
      const idx = userIdx++;
      const u = await prisma.user.create({
        data: {
          fullName: `Test ${suffix} ${uniq}`,
          mobile: `99${String(uniq).slice(-7)}${idx}`,
          email: `test_${suffix}_${uniq}@example.com`,
          employeeId: `TST_${suffix}_${uniq}`,
          department: 'ENGINEERING',
          designation: opts.designation,
          passwordHash: 'hash',
          roleId: opts.roleId,
          status: 'APPROVED',
          stationId: station.id,
          division: 'TEST_DIV',
          zone: 'CR',
          isFaceEnrolled: true,
          faceId: `face_${suffix}_${uniq}`,
        },
      });
      if (opts.assignGate) {
        await prisma.userGate.create({ data: { userId: u.id, gateId: gate.id } });
      }
      return u;
    };

    const userA = await makeUser('GatemanA', { roleId: gatemanRole?.id, assignGate: true, designation: 'Gateman' });
    const userB = await makeUser('GatemanB', { roleId: gatemanRole?.id, assignGate: true, designation: 'Gateman' });
    const userNoGate = await makeUser('NoGate', { roleId: gatemanRole?.id, assignGate: false, designation: 'Station Master' });
    const userPwi = await makeUser('PWI', { roleId: pwiRole?.id ?? devRole?.id, assignGate: true, designation: 'PWI' });

    gatemanAId = userA.id;
    gatemanBId = userB.id;
    stationOnlyUserId = userNoGate.id;
    pwiUserId = userPwi.id;

    const signTok = (u: any, roleName: string) =>
      jwt.sign({ id: u.id, role: roleName, stationId: station.id, division: 'TEST_DIV', zone: 'CR' }, jwtSecret, {
        expiresIn: '1h',
      });

    const tokA = signTok(userA, 'Gateman');
    const tokB = signTok(userB, 'Gateman');
    const tokNoGate = signTok(userNoGate, 'Station Master');
    const tokPwi = signTok(userPwi, pwiRole?.name || 'PWI');

    // 1. Removed manual fallback endpoints return 404
    for (const [method, path] of [
      ['POST', '/attendance/manual-fallback'],
      ['GET', '/attendance/pending-manual'],
      ['POST', '/attendance/approve-manual/1'],
    ] as const) {
      const r = await fetch(`${baseUrl}${path}`, {
        method,
        headers: { Authorization: `Bearer ${tokPwi}`, 'Content-Type': 'application/json' },
        body: method === 'POST' ? '{}' : undefined,
      });
      assert(r.status === 404, `Manual fallback route ${method} ${path} removed (404)`, `got ${r.status}`);
    }

    // 2. User without assigned gate is blocked (NO 400m station fallback)
    const noGateActiveRes = await fetch(`${baseUrl}/attendance/active-duty`, {
      headers: { Authorization: `Bearer ${tokNoGate}` },
    });
    const noGateActive = await noGateActiveRes.json();
    assert(noGateActive.noGateAssigned === true, 'Station-only user without gate gets noGateAssigned: true');
    assert(noGateActive.dutyStatus === 'NO_GATE_ASSIGNED', 'Station-only user gets dutyStatus NO_GATE_ASSIGNED');

    const noGateMarkRes = await fetch(`${baseUrl}/attendance/mark`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${tokNoGate}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ type: 'CHECK_IN', latitude: 25.5941, longitude: 85.1376 }),
    });
    const noGateMark = await noGateMarkRes.json();
    assert(noGateMarkRes.status === 403 && noGateMark.code === 'NO_GATE_ASSIGNED', 'Station-only user blocked with 403 NO_GATE_ASSIGNED');

    // 3. Roster-Free Gateman Check-In eligibility & 150m gate scope
    const aInitRes = await fetch(`${baseUrl}/attendance/active-duty`, {
      headers: { Authorization: `Bearer ${tokA}` },
    });
    const aInit = await aInitRes.json();
    assert(aInit.roster === null, 'Attendance /active-duty has zero roster coupling (roster === null)');
    assert(aInit.allowedRadius === 150 && aInit.targetLocation?.id === gate.id, 'Strict 150m geofence targeting assigned LC Gate');
    assert(aInit.dutyStatus === 'PENDING_CHECK_IN', 'Initial state is PENDING_CHECK_IN immediately after enrollment');
    assert(
      Array.isArray(aInit.handoverContext?.gateStaffMembers) &&
        aInit.handoverContext.gateStaffMembers.some((s: any) => s.id === userB.id),
      'handoverContext includes peer gateman assigned to gate for offline handover picker'
    );

    // 4. Mock GPS detection check
    const mockRes = await fetch(`${baseUrl}/attendance/mark`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${tokA}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ type: 'CHECK_IN', latitude: 25.6000, longitude: 85.1400, isMockedLocation: true }),
    });
    assert(mockRes.status === 403 && (await mockRes.json()).code === 'MOCK_LOCATION_DETECTED', 'Mock GPS blocked with 403');

    // 5. Simulate A Check-In -> Handover Lock prevents A Check-Out while alone
    const todayStr = getISTDateString(new Date());
    const tInA1 = new Date(Date.now() - 2 * 60 * 60 * 1000);
    await prisma.shiftAttendance.create({
      data: {
        userId: userA.id,
        gateId: gate.id,
        stationId: station.id,
        date: todayStr,
        shiftName: 'Gate Duty',
        type: 'CHECK_IN',
        timestamp: tInA1,
        latitude: 25.6000,
        longitude: 85.1400,
        distanceMeters: 12,
        geofencePassed: true,
        similarityScore: 99.1,
        status: 'PRESENT',
        clientPunchId: `ci_a1_${uniq}`,
      },
    });

    const aAloneRes = await (await fetch(`${baseUrl}/attendance/active-duty`, { headers: { Authorization: `Bearer ${tokA}` } })).json();
    assert(aAloneRes.dutyStatus === 'ON_DUTY', 'A is ON_DUTY after Check-In');
    assert(aAloneRes.handoverContext?.isRelieverCheckedIn === false, 'A handoverContext shows reliever NOT checked in yet');

    const aAloneCheckOutRes = await fetch(`${baseUrl}/attendance/mark`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${tokA}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ type: 'CHECK_OUT', latitude: 25.6000, longitude: 85.1400, gateId: gate.id }),
    });
    const aAloneCheckOut = await aAloneCheckOutRes.json();
    assert(
      aAloneCheckOutRes.status === 400 && aAloneCheckOut.code === 'NO_RELIEVER_ON_DUTY',
      'Backend /mark rejects A Check-Out while A is alone at gate (400 NO_RELIEVER_ON_DUTY)'
    );

    // 6. B Checks In -> A's green tick unlocks!
    const tInB1 = new Date(Date.now() - 60 * 60 * 1000);
    await prisma.shiftAttendance.create({
      data: {
        userId: userB.id,
        gateId: gate.id,
        stationId: station.id,
        date: todayStr,
        shiftName: 'Gate Duty',
        type: 'CHECK_IN',
        timestamp: tInB1,
        latitude: 25.6000,
        longitude: 85.1400,
        distanceMeters: 8,
        geofencePassed: true,
        similarityScore: 98.7,
        status: 'PRESENT',
        clientPunchId: `ci_b1_${uniq}`,
      },
    });

    const aRelieved = await (await fetch(`${baseUrl}/attendance/active-duty`, { headers: { Authorization: `Bearer ${tokA}` } })).json();
    assert(
      aRelieved.handoverContext?.isRelieverCheckedIn === true && aRelieved.handoverContext?.reliever?.id === userB.id,
      'A active-duty unlocks handover green tick pointing to Gateman B'
    );

    // 7. A Checks Out -> Returns immediately to PENDING_CHECK_IN & can Check-In unlimited times!
    const tOutA1 = new Date(Date.now() - 55 * 60 * 1000);
    await prisma.shiftAttendance.create({
      data: {
        userId: userA.id,
        gateId: gate.id,
        stationId: station.id,
        date: todayStr,
        shiftName: 'Gate Duty',
        type: 'CHECK_OUT',
        timestamp: tOutA1,
        latitude: 25.6000,
        longitude: 85.1400,
        distanceMeters: 10,
        geofencePassed: true,
        similarityScore: 98.9,
        status: 'PRESENT',
        relieverUserId: userB.id,
        relieverDescription: `Handed over to ${userB.fullName}`,
        clientPunchId: `co_a1_${uniq}`,
      },
    });

    const aAfterOut = await (await fetch(`${baseUrl}/attendance/active-duty`, { headers: { Authorization: `Bearer ${tokA}` } })).json();
    assert(aAfterOut.dutyStatus === 'PENDING_CHECK_IN', 'After Check-Out, A immediately returns to PENDING_CHECK_IN (unlimited daily cycles)');

    const bAfterAOut = await (await fetch(`${baseUrl}/attendance/active-duty`, { headers: { Authorization: `Bearer ${tokB}` } })).json();
    assert(
      bAfterAOut.dutyStatus === 'ON_DUTY' && bAfterAOut.handoverContext?.isRelieverCheckedIn === false,
      'B remains ON_DUTY and locked until someone relieves B'
    );

    // A had an earlier 13h10m shift today BEFORE Session 2 above (chronologically valid sequential shifts)
    const tInA2 = new Date(Date.now() - 16 * 60 * 60 * 1000);
    const tOutA2 = new Date(Date.now() - 170 * 60 * 1000); // 2h 50m ago -> 13h 10m duty (> 12h!)
    await prisma.shiftAttendance.createMany({
      data: [
        {
          userId: userA.id,
          gateId: gate.id,
          stationId: station.id,
          date: todayStr,
          shiftName: 'Gate Duty',
          type: 'CHECK_IN',
          timestamp: tInA2,
          latitude: 25.6000,
          longitude: 85.1400,
          distanceMeters: 15,
          geofencePassed: true,
          status: 'PRESENT',
          clientPunchId: `ci_a2_${uniq}`,
        },
        {
          userId: userA.id,
          gateId: gate.id,
          stationId: station.id,
          date: todayStr,
          shiftName: 'Gate Duty',
          type: 'CHECK_OUT',
          timestamp: tOutA2,
          latitude: 25.6000,
          longitude: 85.1400,
          distanceMeters: 15,
          geofencePassed: true,
          status: 'PRESENT',
          clientPunchId: `co_a2_${uniq}`,
        },
      ],
    });

    // 8. Offline Sync Idempotency & Strict Rejection Logging (No MANUAL_PENDING)
    const dupSync = await (
      await fetch(`${baseUrl}/attendance/sync-offline`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${tokA}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({
          punches: [
            {
              clientPunchId: `ci_a1_${uniq}`,
              type: 'CHECK_IN',
              gateId: gate.id,
              latitude: 25.6000,
              longitude: 85.1400,
              isMockedLocation: false,
              clientRecordedAt: tInA1.toISOString(),
            },
          ],
        }),
      })
    ).json();
    assert(dupSync.results[0].success === true && dupSync.results[0].alreadySynced === true, 'Duplicate clientPunchId returns idempotent success without duplicating rows');

    const badImgBase64 = Buffer.from('not-a-valid-face-image').toString('base64');
    const rejSync = await (
      await fetch(`${baseUrl}/attendance/sync-offline`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${tokA}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({
          punches: [
            {
              clientPunchId: `bad_face_${uniq}`,
              type: 'CHECK_IN',
              gateId: gate.id,
              latitude: 25.6000,
              longitude: 85.1400,
              isMockedLocation: false,
              clientRecordedAt: new Date().toISOString(),
              imageBase64: badImgBase64,
            },
          ],
        }),
      })
    ).json();
    assert(
      rejSync.results[0].success === false &&
        rejSync.results[0].retryable === false &&
        rejSync.results[0].error === 'FACE_NOT_MATCHED',
      'Invalid offline biometric punch is strictly rejected (no MANUAL_PENDING fallback)'
    );
    const manualRows = await prisma.shiftAttendance.count({
      where: { gateId: gate.id, status: 'MANUAL_PENDING' },
    });
    assert(manualRows === 0, 'Zero MANUAL_PENDING rows created anywhere');

    // 9. Supervisor Emergency End Duty on B -> Releases gate + makes gate UNMANNED
    const nonSupForce = await fetch(`${baseUrl}/attendance/supervisor-force-checkout`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${tokA}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ userId: userB.id, gateId: gate.id, reason: 'Unauthorized attempt' }),
    });
    assert(nonSupForce.status === 403, 'Gateman forbidden from calling supervisor-force-checkout (403)');

    const supForceRes = await fetch(`${baseUrl}/attendance/supervisor-force-checkout`, {
      method: 'POST',
      headers: { Authorization: `Bearer ${tokPwi}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ userId: userB.id, gateId: gate.id, reason: 'Phone battery died during handover' }),
    });
    const supForce = await supForceRes.json();
    assert(supForceRes.status === 200 && supForce.success === true, 'PWI supervisor-force-checkout succeeds on stuck ON_DUTY session');

    const matrixData = await (
      await fetch(`${baseUrl}/attendance/station-matrix?stationId=${station.id}`, {
        headers: { Authorization: `Bearer ${tokPwi}` },
      })
    ).json();
    const testGateMatrix = (matrixData.matrix || []).find((m: any) => m.gateId === gate.id);
    assert(testGateMatrix && testGateMatrix.onDutyCount === 0 && testGateMatrix.currentStatus === 'UNMANNED', 'Station matrix reflects UNMANNED (0 ON_DUTY) after emergency close');

    // 10. Attendance Register & Exceptions Reports Verification
    const registerData = await (
      await fetch(`${baseUrl}/reports/attendance?gateId=${gate.id}&startDate=${todayStr}&endDate=${todayStr}`, {
        headers: { Authorization: `Bearer ${tokPwi}` },
      })
    ).json();
    assert(
      registerData.records.length === 3,
      `Attendance register keeps all 3 distinct same-day sessions uncollapsed (got ${registerData.records.length})`
    );

    const excData = await (
      await fetch(`${baseUrl}/reports/attendance-exceptions?gateId=${gate.id}&startDate=${todayStr}&endDate=${todayStr}`, {
        headers: { Authorization: `Bearer ${tokPwi}` },
      })
    ).json();
    const excTypes = new Set((excData.exceptions || []).map((e: any) => e.exceptionType));
    assert(!excTypes.has('LATE_ARRIVAL'), 'Exceptions exclude LATE_ARRIVAL completely');
    assert(excTypes.has('EXTENDED_DUTY'), 'Exceptions flag >12h EXTENDED_DUTY session');
    assert(excTypes.has('UNMANNED_GATE'), 'Exceptions flag UNMANNED_GATE (0 ON_DUTY)');
    assert(excTypes.has('OFFLINE_SYNC_REJECTED'), 'Exceptions log OFFLINE_SYNC_REJECTED');
    assert(excTypes.has('SUPERVISOR_FORCE_CHECKOUT'), 'Exceptions log SUPERVISOR_FORCE_CHECKOUT');

    console.log('\n========================================================================');
    console.log(`🎉 BACKEND E2E RESULT: ${passed}/${passed + failed} PASSED`);
    console.log('========================================================================');
  } finally {
    // Cleanup temporary test data cleanly
    try {
      if (testGateId) {
        await prisma.attendanceExceptionLog.deleteMany({ where: { gateId: testGateId } });
        await prisma.shiftAttendance.deleteMany({ where: { gateId: testGateId } });
        await prisma.userGate.deleteMany({ where: { gateId: testGateId } });
        await prisma.lCGate.deleteMany({ where: { id: testGateId } });
      }
      const userIds = [gatemanAId, gatemanBId, stationOnlyUserId, pwiUserId].filter((id): id is number => id !== null);
      if (userIds.length > 0) {
        await prisma.user.deleteMany({ where: { id: { in: userIds } } });
      }
      if (testStationId) {
        await prisma.station.deleteMany({ where: { id: testStationId } });
      }
    } catch (cleanupErr) {
      console.error('Cleanup warning:', cleanupErr);
    }
    await new Promise<void>((resolve) => server.close(() => resolve()));
    await prisma.$disconnect();
  }
}

runAttendanceEndToEndTests();
