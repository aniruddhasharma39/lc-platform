import { Jimp } from 'jimp';
import { prisma } from './prisma';
import { getExamCompliance } from '../routes/roster';

const GEMINI_MODELS = [
  'gemini-flash-latest',
  'gemini-3-flash-preview',
  'gemini-3.1-flash-lite',
  'gemini-2.5-flash-lite'
];

/**
 * Detects correct image MIME type from buffer magic bytes if mimeType is octet-stream or missing
 */
function detectMimeType(buffer: Buffer, originalMime?: string): string {
  if (originalMime && originalMime.startsWith('image/') && originalMime !== 'application/octet-stream') {
    return originalMime;
  }
  if (buffer && buffer.length >= 4) {
    if (buffer[0] === 0xFF && buffer[1] === 0xD8 && buffer[2] === 0xFF) return 'image/jpeg';
    if (buffer[0] === 0x89 && buffer[1] === 0x50 && buffer[2] === 0x4E && buffer[3] === 0x47) return 'image/png';
    if (buffer[0] === 0x47 && buffer[1] === 0x49 && buffer[2] === 0x46) return 'image/gif';
    if (buffer[0] === 0x52 && buffer[1] === 0x49 && buffer[2] === 0x46 && buffer[3] === 0x46) return 'image/webp';
  }
  return 'image/jpeg';
}

export type RosterPeriodType = 'AUTO' | 'DAILY' | 'WEEKLY' | 'MONTHLY' | 'YEARLY_CYCLICAL';
export type RosterShiftRegime = 'AUTO' | '8_HOUR_3_SHIFT' | '12_HOUR_2_SHIFT';

export interface RosterScanOptions {
  division?: string;
  hintGateId?: number;
  hintStationId?: number;
  weekStartDate?: string;
  periodType?: RosterPeriodType;
  shiftRegime?: RosterShiftRegime;
}

export interface ExtractedShiftTiming {
  name: string;
  startTime: string; // HH:mm
  endTime: string;   // HH:mm
  code: string;      // e.g. "06-14", "14-22", "22-06", "08-20"
}

export interface ExtractedStaffAssignment {
  rawName: string;
  staffCode?: string | null; // e.g. "A", "B", "C" on annual A/B/C matrix sheets
  designation?: string;
  employeeId?: string | null;
  schedule: Record<string, string>; // { "Sunday": "06-14", "Monday": "W/R", ... }
}

export interface ExtractedAnnualMatrix {
  year?: number;
  staffLegend?: Record<string, string>; // { "A": "MAHENDRA MAHAWAR", "B": "SANJAY KUMAR", "C": "DHARMENDRA" }
  months?: Record<string, Record<string, { day?: string; night?: string }>>; // { "1": { "1": { "day": "C", "night": "B" } } }
}

export interface ExtractedRosterJson {
  gate?: {
    lcNumber?: string;
    zone?: string | null;
    division?: string | null;
    section?: string | null;
    stationName?: string;
    stationCode?: string;
    km?: string | null;
  };
  periodType?: RosterPeriodType;
  shiftRegime?: RosterShiftRegime;
  week?: {
    startDate?: string;
    endDate?: string;
    rawDateText?: string;
  };
  dateRange?: {
    startDate?: string;
    endDate?: string;
    targetDate?: string;
    month?: number;
    year?: number;
    rawDateText?: string;
  };
  shiftTimings?: ExtractedShiftTiming[];
  staffAssignments?: ExtractedStaffAssignment[];
  annualMatrix?: ExtractedAnnualMatrix;
  authorities?: {
    preparedByPwi?: string;
    countersignedByCpwi?: string;
  };
  notes?: string;
}

export interface ReconciledStaffRow {
  rawName: string;
  staffCode?: string | null;
  rawDesignation?: string;
  rawEmployeeId?: string | null;
  matchedUser: {
    id: number;
    fullName: string;
    employeeId: string;
    mobile: string;
    email: string;
    designation: string;
    role: string;
    pmeExpiryDate: string | null;
    rcExpiryDate: string | null;
    pmeStatus: 'VALID' | 'DUE_SOON' | 'EXPIRED' | 'NOT_SET';
    rcStatus: 'VALID' | 'DUE_SOON' | 'EXPIRED' | 'NOT_SET';
    stationName?: string;
  } | null;
  matchConfidence: number; // 0.0 to 1.0
  schedule: Record<string, string>; // Sunday -> Saturday or date keys
  dateAssignments: Array<{
    date: string;
    dayOfWeek: string;
    shiftCode: string;
    startTime: string;
    endTime: string;
    shiftName: string;
    isSplitShift?: boolean;
    secondaryStart?: string | null;
    secondaryEnd?: string | null;
  }>;
}

export interface ReconciledRosterResult {
  success: boolean;
  modelUsed: string;
  periodType: RosterPeriodType;
  shiftRegime: RosterShiftRegime;
  gate: {
    id: number;
    lcNumber: string;
    locationName: string;
    stationId: number | null;
    stationName: string;
    division: string;
    matchedBy: 'EXACT' | 'FUZZY' | 'FALLBACK';
  };
  weekStartDate: string;
  weekEndDate: string;
  days: Array<{ dayOfWeek: string; date: string; dayLabel?: string }>;
  shiftTimings: ExtractedShiftTiming[];
  staffRows: ReconciledStaffRow[];
  candidateGatemen: Array<{
    id: number;
    fullName: string;
    employeeId: string;
    designation: string;
    role: string;
    pmeStatus: string;
    rcStatus: string;
    isGateAssigned?: boolean;
    stationName?: string;
  }>;
  authorities: {
    preparedByPwi: string;
    countersignedByCpwi: string;
  };
  rawExtraction: ExtractedRosterJson;
  warnings: string[];
}

/**
 * Calculates string similarity between two names (0.0 to 1.0)
 */
function calculateNameSimilarity(a: string, b: string): number {
  if (!a || !b) return 0;
  const cleanName = (s: string) =>
    s
      .toLowerCase()
      .replace(/^[a-z]\s*[-–—:.]\s*/i, '') // strip slot prefix like "A-", "B-", "C-"
      .replace(/^\d+\s*[.)\-:]\s*/, '')    // strip leading row numbers like "1.", "2)"
      .replace(/^(shri|smt|mr|mrs|ms|gateman|gk|restkeeper|rk)\.?\s+/i, '')
      .replace(/[^a-z0-9\s]/g, ' ')
      .replace(/\s+/g, ' ')
      .trim();

  const cleanA = cleanName(a);
  const cleanB = cleanName(b);

  if (cleanA === cleanB) return 1.0;
  if (cleanA.includes(cleanB) || cleanB.includes(cleanA)) return 0.92;

  const tokensA = new Set(cleanA.split(/\s+/).filter(Boolean));
  const tokensB = new Set(cleanB.split(/\s+/).filter(Boolean));

  let intersection = 0;
  tokensA.forEach(t => {
    if (tokensB.has(t)) intersection++;
  });

  const union = new Set([...tokensA, ...tokensB]).size;
  const tokenScore = union > 0 ? intersection / union : 0;

  // Levenshtein distance ratio
  const maxLen = Math.max(cleanA.length, cleanB.length);
  if (maxLen === 0) return 1.0;
  const dist = levenshteinDistance(cleanA, cleanB);
  const levScore = 1 - dist / maxLen;

  return Math.max(tokenScore, levScore);
}

function levenshteinDistance(s1: string, s2: string): number {
  const m = s1.length;
  const n = s2.length;
  const dp: number[][] = Array.from({ length: m + 1 }, () => Array(n + 1).fill(0));

  for (let i = 0; i <= m; i++) dp[i][0] = i;
  for (let j = 0; j <= n; j++) dp[0][j] = j;

  for (let i = 1; i <= m; i++) {
    for (let j = 1; j <= n; j++) {
      if (s1[i - 1] === s2[j - 1]) {
        dp[i][j] = dp[i - 1][j - 1];
      } else {
        dp[i][j] = 1 + Math.min(dp[i - 1][j], dp[i][j - 1], dp[i - 1][j - 1]);
      }
    }
  }
  return dp[m][n];
}

/**
 * Standardize shift codes from raw OCR values
 */
function normalizeShiftCode(rawCode: string | undefined, defaultRegime?: string): string {
  if (!rawCode) return '-';
  const c = rawCode.trim().toUpperCase();

  if (c === 'W/R' || c === 'WR' || c === 'REST' || c === 'WEEKLY REST' || c === 'R' || c === 'CR') return 'W/R';
  if (c === 'N/R' || c === 'NR' || c === 'NIGHT REST') return 'N/R';
  if (c === '-' || c === 'OFF' || c === 'RELIEF' || c === 'NIL' || c === 'NA' || c === 'CL' || c === 'LAP') return '-';

  // Common Indian Railway single-letter codes
  if (c === 'M' || c === 'MORNING' || c === '1ST' || c === 'FIRST') return '06-14';
  if (c === 'E' || c === 'EVENING' || c === '2ND' || c === 'SECOND') return '14-22';
  if (c === 'N' || c === 'NIGHT' || c === '3RD' || c === 'THIRD') {
    return defaultRegime === '12_HOUR_2_SHIFT' ? '20-08' : '22-06';
  }
  if (c === 'D' || c === 'DAY') return defaultRegime === '12_HOUR_2_SHIFT' ? '08-20' : '07-19';
  if (c === 'G' || c === 'GEN' || c === 'GENERAL') return '09-17';

  // Extract ALL time ranges in the cell (supports split shifts like "00-07 + 19-24" or "00-07\n19-24")
  const allMatches = Array.from(
    c.matchAll(/(\d{1,2})(?:[:.](\d{2}))?\s*(?:-|TO|–|—)\s*(\d{1,2})(?:[:.](\d{2}))?/gi)
  );
  if (allMatches.length >= 2) {
    const formatted = allMatches.slice(0, 2).map((m) => {
      const sh = m[1].padStart(2, '0');
      const sm = m[2] || '00';
      const eh = m[3].padStart(2, '0');
      const em = m[4] || '00';
      return (sm !== '00' || em !== '00') ? `${sh}:${sm}-${eh}:${em}` : `${sh}-${eh}`;
    });
    return `${formatted[0]} + ${formatted[1]}`;
  }
  if (allMatches.length === 1) {
    const m = allMatches[0];
    const startH = m[1].padStart(2, '0');
    const startM = m[2] || '00';
    const endH = m[3].padStart(2, '0');
    const endM = m[4] || '00';
    const baseCode = (startM !== '00' || endM !== '00') ? `${startH}:${startM}-${endH}:${endM}` : `${startH}-${endH}`;
    if (/\bN\/?R\b|NIGHT\s*REST/i.test(c)) return `${baseCode} + N/R`;
    if (/\bW\/?R\b|WEEKLY\s*REST/i.test(c)) return `${baseCode} + W/R`;
    return baseCode;
  }

  return rawCode.trim();
}

function resolveTimesFromCode(
  normCode: string,
  shiftTimings: ExtractedShiftTiming[],
  effectiveRegime: RosterShiftRegime
): {
  startTime: string;
  endTime: string;
  shiftName: string;
  isSplitShift?: boolean;
  secondaryStart?: string | null;
  secondaryEnd?: string | null;
} {
  if (normCode === 'W/R') return { startTime: '00:00', endTime: '00:00', shiftName: 'Weekly Rest (W/R)' };
  if (normCode === 'N/R') return { startTime: '00:00', endTime: '00:00', shiftName: 'Night Rest (N/R)' };
  if (normCode === '-') return { startTime: '00:00', endTime: '00:00', shiftName: 'Off / Not Assigned' };

  if (normCode.includes('+')) {
    const parts = normCode.split('+').map(p => p.trim()).filter(Boolean);
    const primary = resolveTimesFromCode(parts[0], shiftTimings, effectiveRegime);
    if (parts[1] === 'N/R' || parts[1] === 'W/R') {
      return {
        startTime: primary.startTime,
        endTime: primary.endTime,
        shiftName: `${primary.shiftName} + ${parts[1]}`,
        isSplitShift: false,
      };
    }
    const secondary = resolveTimesFromCode(parts[1], shiftTimings, effectiveRegime);
    return {
      startTime: primary.startTime,
      endTime: primary.endTime,
      shiftName: `Split Shift (${parts[0]} & ${parts[1]})`,
      isSplitShift: true,
      secondaryStart: secondary.startTime,
      secondaryEnd: secondary.endTime,
    };
  }

  const timing = shiftTimings.find(st => st.code === normCode);
  if (timing) {
    return {
      startTime: timing.startTime,
      endTime: timing.endTime,
      shiftName: timing.name,
    };
  }

  const knownMap: Record<string, { startTime: string; endTime: string; shiftName: string }> = {
    '06-14': { startTime: '06:00', endTime: '14:00', shiftName: 'Morning Shift' },
    '14-22': { startTime: '14:00', endTime: '22:00', shiftName: 'Evening Shift' },
    '22-06': { startTime: '22:00', endTime: '06:00', shiftName: 'Night Shift' },
    '08-20': { startTime: '08:00', endTime: '20:00', shiftName: 'Day Shift' },
    '20-08': { startTime: '20:00', endTime: '08:00', shiftName: 'Night Shift' },
    '07-19': { startTime: '07:00', endTime: '19:00', shiftName: 'Day Shift' },
    '19-24': { startTime: '19:00', endTime: '24:00', shiftName: 'Evening Shift' },
    '00-07': { startTime: '00:00', endTime: '07:00', shiftName: 'Night Shift' },
    '09-17': { startTime: '09:00', endTime: '17:00', shiftName: 'General Shift' },
  };
  if (knownMap[normCode]) return knownMap[normCode];

  const hhmmMatch = normCode.match(/^(\d{1,2})(?::(\d{2}))?-(\d{1,2})(?::(\d{2}))?$/);
  if (hhmmMatch) {
    const startTime = `${hhmmMatch[1].padStart(2, '0')}:${hhmmMatch[2] || '00'}`;
    const endH = hhmmMatch[3].padStart(2, '0');
    const endTime = `${endH}:${hhmmMatch[4] || '00'}`;
    return { startTime, endTime, shiftName: `Shift (${startTime} - ${endTime})` };
  }

  const defaultStart = effectiveRegime === '12_HOUR_2_SHIFT' ? '08:00' : '06:00';
  const defaultEnd = effectiveRegime === '12_HOUR_2_SHIFT' ? '20:00' : '14:00';
  return { startTime: defaultStart, endTime: defaultEnd, shiftName: 'Shift' };
}

/**
 * Calls Gemini Vision API with an image buffer to extract weekly roster data
 */
export async function analyzeRosterChartWithGemini(
  imageBuffer: Buffer,
  mimeType: string = 'image/jpeg',
  options: RosterScanOptions = {}
): Promise<ReconciledRosterResult> {
  const rawKey = process.env.GEMINI_API_KEY || '';
  const apiKey = rawKey.trim().replace(/^["'\s\\]+|["'\s\\]+$/g, '').trim();
  if (!apiKey) {
    throw new Error('GEMINI_API_KEY environment variable is not set.');
  }

  let processedBuffer = imageBuffer;
  let effectiveMimeType = detectMimeType(imageBuffer, mimeType);
  try {
    const img = await Jimp.read(imageBuffer);
    if (img.bitmap && (img.bitmap.width > 1800 || img.bitmap.height > 1800)) {
      if (img.bitmap.width >= img.bitmap.height) {
        img.resize({ w: 1800 });
      } else {
        img.resize({ h: 1800 });
      }
      processedBuffer = await img.getBuffer('image/jpeg', { quality: 85 });
      effectiveMimeType = 'image/jpeg';
    }
  } catch (resizeErr) {
    console.warn('[GeminiVision] Jimp resize skipped, using original buffer:', resizeErr);
  }
  const base64Data = processedBuffer.toString('base64');

  const periodHint = options.periodType && options.periodType !== 'AUTO'
    ? `The supervisor specified this is a ${options.periodType} duty roster.`
    : 'Auto-detect whether this is a DAILY (1 day), WEEKLY (7 days), MONTHLY (28-31 days), or YEARLY_CYCLICAL (master rotating pattern) roster.';

  const regimeHint = options.shiftRegime && options.shiftRegime !== 'AUTO'
    ? `The supervisor specified this gate operates under a ${options.shiftRegime === '12_HOUR_2_SHIFT' ? '12-hour (2 shifts: Day/Night)' : '8-hour (3 shifts: Morning/Evening/Night)'} regime.`
    : 'Detect whether the gate follows 8-hour (3 shifts: Morning, Evening, Night) or 12-hour (2 shifts: Day, Night) shifts.';

  const promptText = `
You are an expert Indian Railways Level Crossing (LC) Gate Duty Roster digitization engine.
Analyze the provided duty roster chart image (Official LC Gate Duty Roster prepared by PWI / JE P-Way and countersigned by CPWI / SSE P-Way).
${periodHint}
${regimeHint}
Extract all details with extreme precision into a JSON object conforming exactly to the schema.

Guidelines:
1. "gate": Identify LC Gate Number (e.g. "LC-30", "LC-40", "Gate 30"), Railway Zone (e.g. "Central Railway", "Western Railway", "CR", "WR" — NEVER put Zone into "division"), Railway Division ONLY if explicitly printed (e.g. "Mumbai CST", "Pune", "Bhusaval"; if only Zone and Section are printed, set "division" to null), Section if printed (e.g. "PEN-KASU"), Station Name/Code, and KM if printed (e.g. "114/6-7").
2. "periodType": "DAILY", "WEEKLY", "MONTHLY", or "YEARLY_CYCLICAL".
3. "shiftRegime": "8_HOUR_3_SHIFT" (Morning 06-14, Evening 14-22, Night 22-06) or "12_HOUR_2_SHIFT" (Day 08-20, Night 20-08 or 07-19, 19-07).
4. "dateRange":
   - "startDate": Start Date in YYYY-MM-DD format (if year missing, assume 2026).
   - "endDate": End Date in YYYY-MM-DD format.
   - "targetDate": For DAILY rosters, the single date in YYYY-MM-DD format.
   - "month": Month number (1-12) for MONTHLY rosters.
   - "year": Year (e.g. 2026).
   - "rawDateText": Raw text of the dates shown on chart.
5. "shiftTimings": Identify shift definitions.
   - For 8-hr: Morning 06:00-14:00 ("06-14"), Evening 14:00-22:00 ("14-22"), Night 22:00-06:00 ("22-06").
   - For 12-hr: Day 08:00-20:00 ("08-20"), Night 20:00-08:00 ("20-08") or 07:00-19:00 ("07-19"), 19:00-07:00 ("19-07").
6. "staffAssignments" & "annualMatrix":
   - IMPORTANT: Check if the sheet is an **Annual Duty Roster A/B/C Matrix** (columns JAN..DEC with Day/Night sub-columns, rows 1st..31st, and cells containing person letters A, B, C, and header legend like "A-MAHENDRA MAHAWAR", "B-SANJAY KUMAR", "C-DHARMENDRA"):
     * If YES:
       - Set "periodType": "YEARLY_CYCLICAL".
       - Populate "annualMatrix":
         * "year": year from title (e.g. 2026)
         * "staffLegend": { "A": "MAHENDRA MAHAWAR", "B": "SANJAY KUMAR", "C": "DHARMENDRA" }
         * "months": { "1": { "1": { "day": "C", "night": "B" }, ... }, ... "12": { ... } } (month keys "1".."12", day keys "1".."31", values "A"/"B"/"C"/"-").
       - Also populate "staffAssignments" with one entry per legend letter (with "staffCode": "A", "rawName": "MAHENDRA MAHAWAR", "schedule": {}). NEVER put "A", "B", or "C" as shift codes in "schedule".
     * If NO (standard Daily / Weekly / Monthly / Cyclical staff-row chart):
       - For each staff member in the table rows:
         - "rawName": full name as written on the sheet (without A-/B-/C- prefix if any)
         - "staffCode": null
         - "designation": "Gateman", "Restkeeper", "Relief Gateman", etc.
         - "employeeId": token or employee ID if present, otherwise null
         - "schedule": an object mapping day identifier to shift code:
           * For WEEKLY: keys are "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday".
           * For MONTHLY: keys are "1", "2", "3", ... "30" / "31" or dates.
           * For DAILY: key is the target date (e.g. "2026-11-17") or day name.
           * For YEARLY_CYCLICAL (7-day repeating): MUST populate all 7 keys "Sunday".."Saturday".
           * Values MUST be shift timings ("06-14", "14-22", "22-06", "08-20", "20-08", "07-19", "19-24", "00-07", "M", "E", "N", "D"), "W/R", "N/R", or "-". NEVER use person letters "A", "B", "C" as shift codes.
           * IMPORTANT FOR SPLIT/TWO-LINE CELLS: If a cell contains TWO timings on two lines (e.g. "00-07" and "19-24"), you MUST return BOTH joined by " + " (e.g. "00-07 + 19-24"). If a cell has a timing AND "N/R" or "W/R" (e.g. "00-07" and "N/R"), return "00-07 + N/R" — NEVER drop either line.
7. "authorities":
   - "preparedByPwi": signature or name of PWI / JE P-Way if indicated
   - "countersignedByCpwi": signature or name of CPWI / SSE P-Way if indicated

Return ONLY raw JSON in this exact structure:
{
  "gate": {
    "lcNumber": "LC-30",
    "zone": "Central Railway",
    "division": "Mumbai CST",
    "section": "PEN-KASU",
    "stationName": "Kasu",
    "stationCode": "KASU",
    "km": "114/6-7"
  },
  "periodType": "WEEKLY",
  "shiftRegime": "8_HOUR_3_SHIFT",
  "dateRange": {
    "startDate": "2026-11-15",
    "endDate": "2026-11-21",
    "rawDateText": "15/11/2026 to 21/11/2026"
  },
  "shiftTimings": [
    { "name": "Morning Shift", "startTime": "06:00", "endTime": "14:00", "code": "06-14" },
    { "name": "Evening Shift", "startTime": "14:00", "endTime": "22:00", "code": "14-22" },
    { "name": "Night Shift", "startTime": "22:00", "endTime": "06:00", "code": "22-06" }
  ],
  "staffAssignments": [
    {
      "rawName": "Garv Pancholi",
      "designation": "Restkeeper",
      "employeeId": "1234",
      "schedule": {
        "Sunday": "06-14",
        "Monday": "06-14",
        "Tuesday": "06-14",
        "Wednesday": "W/R",
        "Thursday": "14-22",
        "Friday": "14-22",
        "Saturday": "14-22"
      }
    }
  ],
  "authorities": {
    "preparedByPwi": "Signed",
    "countersignedByCpwi": "Signed"
  },
  "notes": ""
}
`;

  let lastError: any = null;
  let rawJson: ExtractedRosterJson | null = null;
  let activeModel = GEMINI_MODELS[0];

  for (const model of GEMINI_MODELS) {
    try {
      const url = `https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent?key=${apiKey}`;
      const response = await fetch(url, {
        method: 'POST',
        signal: AbortSignal.timeout(25000),
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          contents: [{
            parts: [
              { text: promptText },
              {
                inline_data: {
                  mime_type: effectiveMimeType,
                  data: base64Data
                }
              }
            ]
          }],
          generationConfig: {
            responseMimeType: 'application/json',
            maxOutputTokens: 16384
          }
        })
      });

      if (!response.ok) {
        const errorText = await response.text();
        console.warn(`[GeminiVision] Model ${model} returned HTTP ${response.status}: ${errorText.slice(0, 300)}`);
        let detailMsg = `HTTP ${response.status}`;
        try {
          const parsed = JSON.parse(errorText);
          if (parsed?.error?.message) detailMsg = parsed.error.message;
        } catch (_) { }
        lastError = new Error(detailMsg);
        continue;
      }

      const resData: any = await response.json();
      const text = resData?.candidates?.[0]?.content?.parts?.[0]?.text;
      if (!text) {
        console.warn(`[GeminiVision] Model ${model} returned empty candidate text.`);
        continue;
      }

      // Parse JSON safely
      const cleanJsonStr = text.replace(/```(?:json)?/gi, '').replace(/```/g, '').trim();
      rawJson = JSON.parse(cleanJsonStr);
      activeModel = model;
      break;
    } catch (err) {
      console.warn(`[GeminiVision] Error invoking model ${model}:`, err);
      lastError = err;
    }
  }

  if (!rawJson) {
    throw new Error(`Failed to extract roster data: ${lastError?.message || 'No candidate response'}`);
  }

  // Database Reconciliation Engine
  return await reconcileRosterExtraction(rawJson, activeModel, options);
}

/**
 * Reconciles Gemini's raw extracted roster JSON against PostgreSQL database
 */
export async function reconcileRosterExtraction(
  raw: ExtractedRosterJson,
  modelUsed: string,
  options: RosterScanOptions = {}
): Promise<ReconciledRosterResult> {
  const warnings: string[] = [];

  // 1. Resolve LC Gate using composite identity: lcNumber + zone + division
  const ZONE_ALIASES: Record<string, string> = {
    cr: 'central railway',
    'central railway': 'central railway',
    wr: 'western railway',
    'western railway': 'western railway',
    sr: 'southern railway',
    'southern railway': 'southern railway',
    nr: 'northern railway',
    'northern railway': 'northern railway',
    er: 'eastern railway',
    'eastern railway': 'eastern railway',
    scr: 'south central railway',
    'south central railway': 'south central railway',
    ser: 'south eastern railway',
    'south eastern railway': 'south eastern railway',
    nwr: 'north western railway',
    'north western railway': 'north western railway',
    wcr: 'west central railway',
    'west central railway': 'west central railway',
    ecr: 'east central railway',
    'east central railway': 'east central railway',
    secr: 'south east central railway',
    'south east central railway': 'south east central railway',
    ncr: 'north central railway',
    'north central railway': 'north central railway',
    ner: 'north eastern railway',
    'north eastern railway': 'north eastern railway',
    nfr: 'northeast frontier railway',
    'northeast frontier railway': 'northeast frontier railway',
    ecor: 'east coast railway',
    'east coast railway': 'east coast railway',
    swr: 'south western railway',
    'south western railway': 'south western railway',
    kr: 'konkan railway',
    'konkan railway': 'konkan railway'
  };

  const normalizeZone = (z?: string | null): string => {
    const cleaned = (z || '').toLowerCase().replace(/[^a-z\s]/g, ' ').replace(/\s+/g, ' ').trim();
    if (!cleaned) return '';
    return ZONE_ALIASES[cleaned] || cleaned;
  };

  const normalizeDivision = (d?: string | null): string => {
    const cleaned = (d || '').toLowerCase().replace(/\b(division|div\.?)\b/gi, '').replace(/\s+/g, ' ').trim();
    if (!cleaned) return '';
    // Ignore if OCR accidentally put a Zone or Section into division
    if (ZONE_ALIASES[cleaned] || cleaned.includes('railway') || cleaned.includes('section')) return '';
    if (cleaned === 'bb' || cleaned === 'csmt' || cleaned === 'mumbai' || cleaned === 'mumbai csmt' || cleaned === 'mumbai cst') {
      return 'mumbai cst';
    }
    return cleaned;
  };

  const normLc = (v: string) =>
    v.toLowerCase().replace(/^(?:gate|lc|no\.?|\s|-|–|—|:)+/gi, '').replace(/^0+(?=\d)/, '').trim();

  let matchedGate: any = null;
  let gateMatchMethod: 'EXACT' | 'FUZZY' | 'FALLBACK' = 'FALLBACK';

  const rawGateLc = raw.gate?.lcNumber || '';
  const digitsMatch = rawGateLc.match(/\d+/);
  const gateNumber = digitsMatch ? digitsMatch[0] : '';
  const stationSelect = { id: true, name: true, code: true, division: true, zone: true };

  // Priority 1: Match by hintGateId (the LC Gate currently selected on the mobile screen)
  if (options.hintGateId) {
    matchedGate = await prisma.lCGate.findUnique({
      where: { id: options.hintGateId },
      include: { station: { select: stationSelect } }
    });
    if (matchedGate) {
      gateMatchMethod = 'EXACT';
      // 1a. Verify scanned sheet LC number matches the selected gate
      if (rawGateLc.trim()) {
        const selectedToken = normLc(matchedGate.lcNumber || '');
        const sheetToken = normLc(rawGateLc);
        if (selectedToken && sheetToken && selectedToken !== sheetToken) {
          throw new Error(`Wrong gate: Selected ${matchedGate.lcNumber}, but sheet is for ${rawGateLc.trim()}.`);
        }
      }
      // 1b. Verify scanned sheet Zone (if explicitly printed) matches gate's Zone
      const sheetZone = normalizeZone(raw.gate?.zone);
      const gateZoneRaw = (matchedGate.zone || matchedGate.station?.zone || '').trim();
      const gateZone = normalizeZone(gateZoneRaw);
      if (sheetZone && gateZone && sheetZone !== gateZone) {
        throw new Error(`Out of scope: Sheet is for ${raw.gate?.zone?.trim()}, gate is ${gateZoneRaw}.`);
      }
      // 1c. Verify scanned sheet Division (if explicitly printed & not a Zone/Section) matches gate's Division
      const sheetDiv = normalizeDivision(raw.gate?.division);
      const gateDivRaw = (matchedGate.division || matchedGate.station?.division || '').trim();
      const gateDiv = normalizeDivision(gateDivRaw);
      if (sheetDiv && gateDiv && sheetDiv !== gateDiv) {
        throw new Error(`Out of scope: Sheet is for ${raw.gate?.division?.trim()}, gate is ${gateDivRaw}.`);
      }
    }
  }

  // Priority 2: Match by extracted lcNumber scoped to user's division (and zone if available)
  if (!matchedGate && rawGateLc) {
    const userDivFilter = (options.division || '').trim();
    const scopeWhere = (userDivFilter && userDivFilter.toLowerCase() !== 'all divisions')
      ? {
          OR: [
            { division: { equals: userDivFilter, mode: 'insensitive' as const } },
            { station: { division: { equals: userDivFilter, mode: 'insensitive' as const } } }
          ]
        }
      : {};

    const candidates = await prisma.lCGate.findMany({
      where: {
        AND: [
          scopeWhere,
          {
            OR: [
              { lcNumber: { equals: rawGateLc, mode: 'insensitive' as const } },
              ...(gateNumber ? [{ lcNumber: { contains: gateNumber, mode: 'insensitive' as const } }] : []),
              { name: { contains: rawGateLc, mode: 'insensitive' as const } }
            ]
          }
        ]
      },
      include: { station: { select: stationSelect } },
      take: 10
    });

    const sheetToken = normLc(rawGateLc);
    const sheetZone = normalizeZone(raw.gate?.zone);
    matchedGate =
      candidates.find((g) => {
        const lcMatch = normLc(g.lcNumber || '') === sheetToken;
        if (!lcMatch) return false;
        const gZone = normalizeZone(g.zone || g.station?.zone);
        return !sheetZone || !gZone || gZone === sheetZone;
      }) ||
      candidates.find((g) => normLc(g.lcNumber || '') === sheetToken) ||
      candidates[0] ||
      null;

    if (matchedGate) {
      gateMatchMethod = 'EXACT';
    }
  }

  // Priority 3: Match first gate in hintStationId
  if (!matchedGate && options.hintStationId) {
    matchedGate = await prisma.lCGate.findFirst({
      where: { stationId: options.hintStationId },
      include: { station: { select: stationSelect } }
    });
    if (matchedGate) gateMatchMethod = 'FALLBACK';
  }

  // Priority 4: Fallback to any gate in division
  if (!matchedGate) {
    matchedGate = await prisma.lCGate.findFirst({
      where: options.division ? {
        OR: [
          { division: { equals: options.division, mode: 'insensitive' } },
          { station: { division: { equals: options.division, mode: 'insensitive' } } }
        ]
      } : {},
      include: { station: { select: stationSelect } }
    });
  }

  if (!matchedGate) {
    throw new Error('Could not identify or associate any LC Gate in the system.');
  }

  // Final Scope check: verify the resolved gate's real DB division matches the user's division
  const userDiv = (options.division || '').trim();
  if (userDiv && userDiv.toLowerCase() !== 'all divisions') {
    const userDivClean = normalizeDivision(userDiv);
    const gateDiv = (matchedGate.division || matchedGate.station?.division || '').trim();

    if (gateDiv && userDivClean && normalizeDivision(gateDiv) !== userDivClean) {
      throw new Error(`Out of scope: Gate belongs to ${gateDiv}.`);
    }
  }

  const effectiveDivision = matchedGate.division || matchedGate.station?.division || options.division || 'Central Railway';

  // Determine Effective Period Type and Shift Regime
  const effectivePeriodType: RosterPeriodType = (options.periodType && options.periodType !== 'AUTO')
    ? options.periodType
    : (raw.periodType || 'WEEKLY');

  const effectiveRegime: RosterShiftRegime = (options.shiftRegime && options.shiftRegime !== 'AUTO')
    ? options.shiftRegime
    : (raw.shiftRegime || '8_HOUR_3_SHIFT');

  // 2. Resolve Days according to periodType (Daily, Weekly, Monthly, Yearly Cyclical)
  const dayNames = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];
  let resolvedDays: Array<{ dayOfWeek: string; date: string; dayLabel?: string }> = [];
  let weekStartDateStr = '';
  let weekEndDateStr = '';

  if (effectivePeriodType === 'DAILY') {
    let targetDateStr = raw.dateRange?.targetDate || raw.dateRange?.startDate || options.weekStartDate || new Date().toISOString().split('T')[0];
    const d = new Date(targetDateStr + 'T00:00:00Z');
    const dow = isNaN(d.getTime()) ? 'Sunday' : dayNames[d.getUTCDay()];
    resolvedDays = [{
      dayOfWeek: dow,
      date: targetDateStr,
      dayLabel: `Day (${targetDateStr})`
    }];
    weekStartDateStr = targetDateStr;
    weekEndDateStr = targetDateStr;
  } else if (effectivePeriodType === 'MONTHLY') {
    const now = new Date();
    const rawDateText = String(raw.dateRange?.rawDateText || '').toLowerCase();
    const explicitMonthInImage = /\b(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec|january|february|march|april|june|july|august|september|october|november|december)\b/.test(rawDateText);
    const hasSelectedWeekDate = Boolean(options.weekStartDate && /^\d{4}-\d{2}-\d{2}$/.test(options.weekStartDate));
    let selectedYear = now.getUTCFullYear();
    let selectedMonth = now.getUTCMonth() + 1;
    if (hasSelectedWeekDate) {
      const anchor = new Date(options.weekStartDate + 'T00:00:00Z');
      // Add 3 days so a Sunday-aligned week like 2026-11-29 resolves to December (2026-12)
      anchor.setUTCDate(anchor.getUTCDate() + 3);
      selectedYear = anchor.getUTCFullYear();
      selectedMonth = anchor.getUTCMonth() + 1;
    }
    const targetYear = raw.dateRange?.year || selectedYear;
    const rawMonth = raw.dateRange?.month;
    const targetMonth = (explicitMonthInImage && rawMonth && rawMonth >= 1 && rawMonth <= 12)
      ? rawMonth
      : (hasSelectedWeekDate ? selectedMonth : (rawMonth || (now.getUTCMonth() + 1)));
    const numDays = new Date(targetYear, targetMonth, 0).getDate();

    resolvedDays = [];
    for (let dayNum = 1; dayNum <= numDays; dayNum++) {
      const padDay = dayNum.toString().padStart(2, '0');
      const padMonth = targetMonth.toString().padStart(2, '0');
      const dateStr = `${targetYear}-${padMonth}-${padDay}`;
      const d = new Date(dateStr + 'T00:00:00Z');
      resolvedDays.push({
        dayOfWeek: dayNames[d.getUTCDay()],
        date: dateStr,
        dayLabel: `Day ${dayNum}`
      });
    }
    weekStartDateStr = resolvedDays[0].date;
    weekEndDateStr = resolvedDays[resolvedDays.length - 1].date;
  } else if (effectivePeriodType === 'YEARLY_CYCLICAL') {
    const matrixMonths = raw.annualMatrix?.months;
    if (matrixMonths && Object.keys(matrixMonths).length > 0) {
      const targetYear = raw.annualMatrix?.year || raw.dateRange?.year || new Date().getFullYear();
      resolvedDays = [];
      for (let m = 1; m <= 12; m++) {
        const monthObj = matrixMonths[String(m)] || matrixMonths[String(m).padStart(2, '0')];
        if (!monthObj) continue;
        const numDays = new Date(targetYear, m, 0).getDate();
        for (let dayNum = 1; dayNum <= numDays; dayNum++) {
          const padM = String(m).padStart(2, '0');
          const padD = String(dayNum).padStart(2, '0');
          const dateStr = `${targetYear}-${padM}-${padD}`;
          const dt = new Date(`${dateStr}T00:00:00Z`);
          resolvedDays.push({
            dayOfWeek: dayNames[dt.getUTCDay()],
            date: dateStr,
            dayLabel: `${padD}/${padM}`
          });
        }
      }
      if (resolvedDays.length > 0) {
        weekStartDateStr = resolvedDays[0].date;
        weekEndDateStr = resolvedDays[resolvedDays.length - 1].date;
      } else {
        resolvedDays = dayNames.map((name) => ({ dayOfWeek: name, date: 'PERMANENT', dayLabel: name }));
        weekStartDateStr = 'PERMANENT';
        weekEndDateStr = 'PERMANENT';
      }
    } else {
      resolvedDays = dayNames.map((name) => ({
        dayOfWeek: name,
        date: 'PERMANENT',
        dayLabel: name
      }));
      weekStartDateStr = 'PERMANENT';
      weekEndDateStr = 'PERMANENT';
    }
  } else {
    // Default WEEKLY (7 days)
    let startDate: Date;
    if (options.weekStartDate && /^\d{4}-\d{2}-\d{2}$/.test(options.weekStartDate)) {
      startDate = new Date(options.weekStartDate + 'T00:00:00Z');
    } else if (raw.dateRange?.startDate && /^\d{4}-\d{2}-\d{2}$/.test(raw.dateRange.startDate)) {
      startDate = new Date(raw.dateRange.startDate + 'T00:00:00Z');
    } else if (raw.week?.startDate && /^\d{4}-\d{2}-\d{2}$/.test(raw.week.startDate)) {
      startDate = new Date(raw.week.startDate + 'T00:00:00Z');
    } else {
      const now = new Date();
      const day = now.getUTCDay();
      startDate = new Date(now);
      startDate.setUTCDate(now.getUTCDate() - day);
    }

    resolvedDays = dayNames.map((name, idx) => {
      const d = new Date(startDate);
      d.setUTCDate(startDate.getUTCDate() + idx);
      return {
        dayOfWeek: name,
        date: d.toISOString().split('T')[0],
        dayLabel: name
      };
    });
    weekStartDateStr = resolvedDays[0].date;
    weekEndDateStr = resolvedDays[6].date;
  }

  const todayIso = new Date().toISOString().split('T')[0];
  if (weekEndDateStr && weekEndDateStr !== 'PERMANENT' && /^\d{4}-\d{2}-\d{2}$/.test(weekEndDateStr) && weekEndDateStr < todayIso) {
    warnings.push(`Extracted period (${weekStartDateStr} to ${weekEndDateStr}) is in the past. Verify the month/year before publishing.`);
  }

  // 3. Resolve Shift Timings
  let shiftTimings: ExtractedShiftTiming[] = [];
  if (Array.isArray(raw.shiftTimings) && raw.shiftTimings.length > 0) {
    shiftTimings = raw.shiftTimings.map(s => ({
      name: s.name || 'Shift',
      startTime: s.startTime || (effectiveRegime === '12_HOUR_2_SHIFT' ? '08:00' : '06:00'),
      endTime: s.endTime || (effectiveRegime === '12_HOUR_2_SHIFT' ? '20:00' : '14:00'),
      code: normalizeShiftCode(s.code || `${s.startTime?.slice(0, 2)}-${s.endTime?.slice(0, 2)}`, effectiveRegime)
    }));
  } else if (effectiveRegime === '12_HOUR_2_SHIFT') {
    shiftTimings = [
      { name: 'Day Shift', startTime: '08:00', endTime: '20:00', code: '08-20' },
      { name: 'Night Shift', startTime: '20:00', endTime: '08:00', code: '20-08' }
    ];
  } else {
    // Default 3-shift 8hr
    shiftTimings = [
      { name: 'Morning Shift', startTime: '06:00', endTime: '14:00', code: '06-14' },
      { name: 'Evening Shift', startTime: '14:00', endTime: '22:00', code: '14-22' },
      { name: 'Night Shift', startTime: '22:00', endTime: '06:00', code: '22-06' }
    ];
  }

  // 4. Fetch Candidate Gatemen & Restkeepers strictly for THIS Gate & Station
  // Priority 1: Gatemen & Restkeepers explicitly assigned to this gate in UserGate
  const gateAssignedUserGates = await prisma.userGate.findMany({
    where: {
      gateId: matchedGate.id,
      user: {
        status: 'APPROVED',
        OR: [
          { role: { name: { in: ['Gateman', 'Restkeeper'] } } },
          { designation: { contains: 'Gateman', mode: 'insensitive' } },
          { designation: { contains: 'Restkeeper', mode: 'insensitive' } }
        ]
      }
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
          station: { select: { id: true, name: true, code: true } }
        }
      }
    },
    orderBy: { user: { fullName: 'asc' } }
  });

  const gateStaffUsers = gateAssignedUserGates.map(ug => ({
    ...ug.user,
    isGateAssigned: true
  }));
  const gateStaffUserIds = new Set(gateStaffUsers.map(u => u.id));

  // Priority 2: Restkeepers and Gatemen belonging to this gate's station (e.g. Kasu station)
  let stationStaffUsers: any[] = [];
  if (matchedGate.stationId) {
    const rawStationStaff = await prisma.user.findMany({
      where: {
        stationId: matchedGate.stationId,
        status: 'APPROVED',
        OR: [
          { role: { name: { in: ['Gateman', 'Restkeeper'] } } },
          { designation: { contains: 'Gateman', mode: 'insensitive' } },
          { designation: { contains: 'Restkeeper', mode: 'insensitive' } }
        ],
        id: { notIn: Array.from(gateStaffUserIds) }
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
        station: { select: { id: true, name: true, code: true } }
      },
      orderBy: { fullName: 'asc' }
    });

    stationStaffUsers = rawStationStaff.map(u => ({
      ...u,
      isGateAssigned: false
    }));
  }

  // Combined candidate pool: Gate-assigned Gatemen first, then Station Restkeepers
  let candidateUsers = [...gateStaffUsers, ...stationStaffUsers];

  // If this gate or station has no staff yet, only then fallback to division
  if (candidateUsers.length === 0) {
    const rawDivisionStaff = await prisma.user.findMany({
      where: {
        status: 'APPROVED',
        OR: [
          { role: { name: { in: ['Gateman', 'Restkeeper'] } } },
          { designation: { contains: 'Gateman', mode: 'insensitive' } },
          { designation: { contains: 'Restkeeper', mode: 'insensitive' } }
        ],
        ...(effectiveDivision ? {
          OR: [
            { division: { equals: effectiveDivision, mode: 'insensitive' } },
            { station: { division: { equals: effectiveDivision, mode: 'insensitive' } } }
          ]
        } : {})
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
        station: { select: { id: true, name: true, code: true } }
      },
      orderBy: { fullName: 'asc' }
    });

    candidateUsers = rawDivisionStaff.map(u => ({
      ...u,
      isGateAssigned: false
    }));
  }

  const candidateGatemenList = candidateUsers.map((u: any) => ({
    id: u.id,
    fullName: u.fullName,
    employeeId: u.employeeId,
    designation: u.designation || u.role?.name || 'Gateman',
    role: u.role?.name || 'Gateman',
    pmeStatus: getExamCompliance(u.pmeExpiryDate),
    rcStatus: getExamCompliance(u.rcExpiryDate),
    isGateAssigned: !!u.isGateAssigned,
    stationName: u.station?.name || ''
  }));

  // 5. Match Staff Rows (Global best-score assignment — prevents lower-confidence rows from stealing exact matches)
  const staffRows: ReconciledStaffRow[] = [];
  let rawStaff: ExtractedStaffAssignment[] = Array.isArray(raw.staffAssignments) ? [...raw.staffAssignments] : [];

  // If Annual A/B/C Matrix was extracted, invert day/night cells into real shift codes per staff letter
  if (raw.annualMatrix?.months && Object.keys(raw.annualMatrix.months).length > 0) {
    const dayShiftCode = shiftTimings[0]?.code || (effectiveRegime === '12_HOUR_2_SHIFT' ? '08-20' : '06-14');
    const nightShiftCode = shiftTimings[1]?.code || (effectiveRegime === '12_HOUR_2_SHIFT' ? '20-08' : '22-06');
    const legend = raw.annualMatrix.staffLegend || {};

    // Ensure every legend letter has a staff entry
    const byLetter = new Map<string, ExtractedStaffAssignment>();
    for (const item of rawStaff) {
      const code = (item.staffCode || '').trim().toUpperCase();
      const inferred = code || (item.rawName.match(/^([A-Z])\s*[-–—:.]/i)?.[1]?.toUpperCase() || '');
      if (inferred) {
        byLetter.set(inferred, { ...item, staffCode: inferred, schedule: { ...(item.schedule || {}) } });
      }
    }
    for (const [letter, name] of Object.entries(legend)) {
      const upper = letter.trim().toUpperCase();
      if (upper && !byLetter.has(upper)) {
        byLetter.set(upper, {
          rawName: String(name).trim(),
          staffCode: upper,
          designation: 'Gateman',
          employeeId: null,
          schedule: {}
        });
      }
    }

    if (byLetter.size > 0) {
      for (const d of resolvedDays) {
        if (!d.date || d.date === 'PERMANENT') continue;
        const parts = d.date.split('-');
        if (parts.length !== 3) continue;
        const mKey = String(parseInt(parts[1], 10));
        const mPad = parts[1];
        const dKey = String(parseInt(parts[2], 10));
        const dPad = parts[2];

        const monthData = raw.annualMatrix.months[mKey] || raw.annualMatrix.months[mPad];
        const cell = monthData ? (monthData[dKey] || monthData[dPad]) : undefined;
        if (!cell) continue;

        const dayLetter = (cell.day || '').trim().toUpperCase();
        const nightLetter = (cell.night || '').trim().toUpperCase();

        for (const [letter, staffItem] of byLetter.entries()) {
          if (dayLetter === letter) {
            staffItem.schedule[d.date] = dayShiftCode;
          } else if (nightLetter === letter) {
            staffItem.schedule[d.date] = nightShiftCode;
          } else if (dayLetter === '-' && nightLetter === '-') {
            staffItem.schedule[d.date] = '-';
          } else {
            staffItem.schedule[d.date] = 'W/R';
          }
        }
      }
      rawStaff = Array.from(byLetter.values());
    }
  }

  // Score every (rowIndex, candidate) pair and assign highest-confidence matches first
  const allPairs: Array<{ rowIdx: number; cand: any; score: number }> = [];
  for (let rowIdx = 0; rowIdx < rawStaff.length; rowIdx++) {
    const item = rawStaff[rowIdx];
    const rawName = item.rawName || 'Unknown Gateman';
    const rawEmpId = item.employeeId;

    for (const cand of candidateUsers) {
      let score = 0;
      if (rawEmpId && cand.employeeId && cand.employeeId.toLowerCase() === rawEmpId.toLowerCase()) {
        score = 1.0;
      } else {
        const sim = calculateNameSimilarity(rawName, cand.fullName);
        score = cand.isGateAssigned && sim >= 0.45 ? Math.min(1.0, sim + 0.12) : sim;
      }
      allPairs.push({ rowIdx, cand, score: Math.min(1.0, score) });
    }
  }

  allPairs.sort((a, b) => b.score - a.score);

  const matchedByRow = new Map<number, { cand: any; score: number }>();
  const usedUserIds = new Set<number>();
  for (const pair of allPairs) {
    if (pair.score < 0.50) break; // Do not force wrong person when similarity is low
    if (matchedByRow.has(pair.rowIdx) || usedUserIds.has(pair.cand.id)) continue;
    matchedByRow.set(pair.rowIdx, { cand: pair.cand, score: pair.score });
    usedUserIds.add(pair.cand.id);
  }

  for (let rowIdx = 0; rowIdx < rawStaff.length; rowIdx++) {
    const item = rawStaff[rowIdx];
    const rawName = item.rawName || 'Unknown Gateman';
    const assigned = matchedByRow.get(rowIdx);
    const bestMatch = assigned?.cand || null;
    const bestScore = assigned ? assigned.score : 0;

    let matchedUserObj: any = null;
    if (bestMatch) {
      matchedUserObj = {
        id: bestMatch.id,
        fullName: bestMatch.fullName,
        employeeId: bestMatch.employeeId,
        mobile: bestMatch.mobile,
        email: bestMatch.email,
        designation: bestMatch.designation || bestMatch.role?.name || 'Gateman',
        role: bestMatch.role?.name || 'Gateman',
        pmeExpiryDate: bestMatch.pmeExpiryDate ? bestMatch.pmeExpiryDate.toISOString().split('T')[0] : null,
        rcExpiryDate: bestMatch.rcExpiryDate ? bestMatch.rcExpiryDate.toISOString().split('T')[0] : null,
        pmeStatus: getExamCompliance(bestMatch.pmeExpiryDate),
        rcStatus: getExamCompliance(bestMatch.rcExpiryDate),
        stationName: bestMatch.station?.name
      };
    } else {
      warnings.push(`Staff member "${rawName}" was not found for this gate. Use + Add Gateman to add or link them.`);
    }

    // Standardize daily schedule across resolved days
    const normalizedSchedule: Record<string, string> = {};
    const dateAssignments: ReconciledStaffRow['dateAssignments'] = [];

    // Build case-insensitive trimmed lookup map so abbreviated/lowercase/cyclical keys resolve cleanly
    const lowerSchedule: Record<string, string> = {};
    if (item.schedule && typeof item.schedule === 'object') {
      for (const [k, v] of Object.entries(item.schedule)) {
        if (v !== undefined && v !== null && String(v).trim() !== '') {
          lowerSchedule[k.trim().toLowerCase()] = String(v).trim();
        }
      }
    }
    const cyclicalFallback =
      lowerSchedule['all'] ||
      lowerSchedule['all days'] ||
      lowerSchedule['daily'] ||
      lowerSchedule['everyday'] ||
      lowerSchedule['shift'] ||
      lowerSchedule['pattern'] ||
      ((item as any).shift ? String((item as any).shift).trim() : undefined);

    for (const d of resolvedDays) {
      const dowLower = d.dayOfWeek.toLowerCase();
      const dowShort = dowLower.slice(0, 3);
      let rawCode: string | undefined =
        lowerSchedule[dowLower] ||
        lowerSchedule[dowShort] ||
        (d.date && d.date !== 'PERMANENT' ? lowerSchedule[d.date.toLowerCase()] : undefined) ||
        (d.dayLabel ? lowerSchedule[d.dayLabel.toLowerCase()] : undefined);

      if (!rawCode && d.date && d.date.includes('-')) {
        const dayNum = parseInt(d.date.split('-')[2], 10);
        if (!isNaN(dayNum)) {
          rawCode = lowerSchedule[dayNum.toString()] || lowerSchedule[dayNum.toString().padStart(2, '0')];
        }
      }

      if (!rawCode && (effectivePeriodType === 'YEARLY_CYCLICAL' || effectivePeriodType === 'DAILY')) {
        rawCode = cyclicalFallback;
      }

      const normCode = normalizeShiftCode(rawCode, effectiveRegime);
      normalizedSchedule[d.dayOfWeek] = normCode;
      // Bug 1.5 fix: only set date key when d.date is a real calendar date (not 'PERMANENT')
      if (d.date && d.date !== 'PERMANENT') {
        normalizedSchedule[d.date] = normCode;
      }

      // Find timing matching code (supports split shifts like "00-07 + 19-24")
      const resolved = resolveTimesFromCode(normCode, shiftTimings, effectiveRegime);

      dateAssignments.push({
        date: d.date,
        dayOfWeek: d.dayOfWeek,
        shiftCode: normCode,
        startTime: resolved.startTime,
        endTime: resolved.endTime,
        shiftName: resolved.shiftName,
        isSplitShift: resolved.isSplitShift || false,
        secondaryStart: resolved.secondaryStart || null,
        secondaryEnd: resolved.secondaryEnd || null
      });
    }

    staffRows.push({
      rawName,
      staffCode: item.staffCode || null,
      rawDesignation: item.designation,
      rawEmployeeId: item.employeeId,
      matchedUser: matchedUserObj,
      matchConfidence: Math.min(1, Math.round(bestScore * 100) / 100),
      schedule: normalizedSchedule,
      dateAssignments
    });
  }

  // If no staff extracted or table was empty, fallback with candidate gatemen assigned to this gate
  if (staffRows.length === 0) {
    warnings.push('No staff assignments were detected from the image. Populated default roster slots.');
    const defaultCode = effectiveRegime === '12_HOUR_2_SHIFT' ? '08-20' : '06-14';
    const defaultStart = effectiveRegime === '12_HOUR_2_SHIFT' ? '08:00' : '06:00';
    const defaultEnd = effectiveRegime === '12_HOUR_2_SHIFT' ? '20:00' : '14:00';
    const defaultName = effectiveRegime === '12_HOUR_2_SHIFT' ? 'Day Shift' : 'Morning Shift';

    for (const u of candidateUsers.slice(0, 3)) {
      const defaultSchedule: Record<string, string> = {};
      const dateAssignments: ReconciledStaffRow['dateAssignments'] = [];
      for (const d of resolvedDays) {
        defaultSchedule[d.dayOfWeek] = defaultCode;
        if (d.date) defaultSchedule[d.date] = defaultCode;
        dateAssignments.push({
          date: d.date,
          dayOfWeek: d.dayOfWeek,
          shiftCode: defaultCode,
          startTime: defaultStart,
          endTime: defaultEnd,
          shiftName: defaultName
        });
      }

      staffRows.push({
        rawName: u.fullName,
        rawDesignation: u.designation || undefined,
        rawEmployeeId: u.employeeId,
        matchedUser: {
          id: u.id,
          fullName: u.fullName,
          employeeId: u.employeeId,
          mobile: u.mobile,
          email: u.email,
          designation: u.designation || u.role?.name || 'Gateman',
          role: u.role?.name || 'Gateman',
          pmeExpiryDate: u.pmeExpiryDate ? u.pmeExpiryDate.toISOString().split('T')[0] : null,
          rcExpiryDate: u.rcExpiryDate ? u.rcExpiryDate.toISOString().split('T')[0] : null,
          pmeStatus: getExamCompliance(u.pmeExpiryDate),
          rcStatus: getExamCompliance(u.rcExpiryDate),
          stationName: u.station?.name
        },
        matchConfidence: 1.0,
        schedule: defaultSchedule,
        dateAssignments
      });
    }
  }

  return {
    success: true,
    modelUsed,
    periodType: effectivePeriodType,
    shiftRegime: effectiveRegime,
    gate: {
      id: matchedGate.id,
      lcNumber: matchedGate.lcNumber,
      locationName: matchedGate.locationName,
      stationId: matchedGate.stationId,
      stationName: matchedGate.station ? `${matchedGate.station.name} (${matchedGate.station.code})` : 'N/A',
      division: effectiveDivision,
      matchedBy: gateMatchMethod
    },
    weekStartDate: weekStartDateStr,
    weekEndDate: weekEndDateStr,
    days: resolvedDays,
    shiftTimings,
    staffRows,
    candidateGatemen: candidateGatemenList,
    authorities: {
      preparedByPwi: raw.authorities?.preparedByPwi || 'Not Detected',
      countersignedByCpwi: raw.authorities?.countersignedByCpwi || 'Not Detected'
    },
    rawExtraction: raw,
    warnings
  };
}
