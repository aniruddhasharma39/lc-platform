import nodemailer from 'nodemailer';
import { prisma } from './prisma';
import { resolveGateAlertRecipients, resolveRegistrationApprovers } from './railwayHierarchy';

export interface SendEmailResult {
  success: boolean;
  provider?: 'BREVO_API' | 'BREVO_SMTP' | 'SMTP' | 'SIMULATED';
  messageId?: string;
  error?: string;
  reason?: 'SMTP_NOT_CONFIGURED' | 'DELIVERY_FAILED' | 'INVALID_RECIPIENT';
}

function cleanEnv(val: string | undefined, defaultVal = ''): string {
  if (!val) return defaultVal;
  return val.trim().replace(/^["']|["']$/g, '').trim();
}

/**
 * Creates nodemailer transport using environment variables (SMTP fallback)
 */
function getTransporter(portOverride?: number, secureOverride?: boolean) {
  const host = cleanEnv(process.env.SMTP_HOST);
  const port = portOverride !== undefined ? portOverride : parseInt(cleanEnv(process.env.SMTP_PORT, '587'), 10);
  const user = cleanEnv(process.env.SMTP_USER);
  const pass = cleanEnv(process.env.SMTP_PASS);
  const secure = secureOverride !== undefined ? secureOverride : (cleanEnv(process.env.SMTP_SECURE) === 'true' || port === 465);

  if (!host || !user || !pass) {
    return null;
  }

  return nodemailer.createTransport({
    host,
    port,
    secure,
    auth: { user, pass },
    connectionTimeout: 8000,
    greetingTimeout: 8000,
    socketTimeout: 12000,
  });
}

/**
 * Format date into Indian Standard Time (IST) string: DD-MM-YYYY HH:mm
 */
function formatIstDateTime(date: Date = new Date()): string {
  const utc = date.getTime() + (date.getTimezoneOffset() * 60000);
  const istTime = new Date(utc + (3600000 * 5.5));

  const pad = (n: number) => String(n).padStart(2, '0');
  const day = pad(istTime.getDate());
  const month = pad(istTime.getMonth() + 1);
  const year = istTime.getFullYear();
  const hours = pad(istTime.getHours());
  const minutes = pad(istTime.getMinutes());

  return `${day}-${month}-${year} ${hours}:${minutes}`;
}

/**
 * Clean & validate email address
 */
function isValidEmail(email: string): boolean {
  if (!email || typeof email !== 'string') return false;
  const clean = email.trim();
  if (clean.startsWith('temp-') || clean.includes('@example.com')) return false;
  const regex = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
  return regex.test(clean);
}

/**
 * Send transactional email via Brevo REST API v3 (POST https://api.brevo.com/v3/smtp/email)
 * This runs over standard HTTPS (Port 443) and bypasses any cloud host SMTP port 587/465 blocks.
 */
async function sendViaBrevoApi(options: {
  toEmail: string;
  toName?: string;
  subject: string;
  htmlContent: string;
  textContent?: string;
}): Promise<SendEmailResult> {
  const apiKey = cleanEnv(process.env.BREVO_API_KEY);
  if (!apiKey) {
    return {
      success: false,
      reason: 'SMTP_NOT_CONFIGURED',
      error: 'BREVO_API_KEY is not configured in .env',
    };
  }

  const senderEmail = cleanEnv(process.env.BREVO_SENDER_EMAIL, 'mirthatechnology1@12614487.brevosend.com');
  const senderName = cleanEnv(process.env.BREVO_SENDER_NAME, 'Indian Railways Level Crossing Platform');

  try {
    const payload = {
      sender: {
        name: senderName,
        email: senderEmail,
      },
      to: [
        {
          email: options.toEmail,
          name: options.toName || options.toEmail,
        },
      ],
      subject: options.subject,
      htmlContent: options.htmlContent,
      textContent: options.textContent || undefined,
    };

    const response = await fetch('https://api.brevo.com/v3/smtp/email', {
      method: 'POST',
      headers: {
        'accept': 'application/json',
        'api-key': apiKey,
        'content-type': 'application/json',
      },
      body: JSON.stringify(payload),
    });

    const data: any = await response.json().catch(() => null);

    if (response.ok && data?.messageId) {
      console.log(`✅ [BREVO API] Dispatched email to ${options.toEmail}. Message ID: ${data.messageId}`);
      return {
        success: true,
        provider: 'BREVO_API',
        messageId: data.messageId,
      };
    } else {
      const errorMsg = data?.message || `Brevo API HTTP ${response.status}: ${response.statusText}`;
      console.warn(`⚠️ [BREVO API] Dispatch failed for ${options.toEmail}: ${errorMsg}`);
      return {
        success: false,
        provider: 'BREVO_API',
        reason: 'DELIVERY_FAILED',
        error: errorMsg,
      };
    }
  } catch (err: any) {
    console.error(`❌ [BREVO API] Network exception delivering to ${options.toEmail}:`, err?.message || err);
    return {
      success: false,
      provider: 'BREVO_API',
      reason: 'DELIVERY_FAILED',
      error: err?.message || 'Network error communicating with Brevo API',
    };
  }
}

/**
 * Universal email dispatcher:
 * 1. Checks BREVO_API_KEY -> Uses Brevo REST API v3
 * 2. Checks SMTP_HOST (Brevo SMTP relay: smtp-relay.brevo.com) -> Uses Nodemailer
 * 3. Graceful fallback with clear diagnostic messages
 */
export async function sendEmail(options: {
  toEmail: string;
  toName?: string;
  subject: string;
  htmlContent: string;
  textContent?: string;
}): Promise<SendEmailResult> {
  const cleanEmail = options.toEmail.trim().toLowerCase();
  if (!isValidEmail(cleanEmail)) {
    return {
      success: false,
      reason: 'INVALID_RECIPIENT',
      error: `Invalid recipient email address: "${options.toEmail}"`,
    };
  }

  // 1. Prioritize Brevo REST API v3 (unaffected by cloud firewall port restrictions)
  if (process.env.BREVO_API_KEY) {
    const apiResult = await sendViaBrevoApi({ ...options, toEmail: cleanEmail });
    if (apiResult.success) {
      return apiResult;
    }
    console.warn(`⚠️ [EMAIL DISPATCH] Brevo API failed (${apiResult.error}). Attempting SMTP fallback...`);
  }

  // 2. Try Nodemailer transport (Brevo SMTP relay or custom SMTP)
  const transporter = getTransporter();
  if (transporter) {
    let fromAddress =
      cleanEnv(process.env.SMTP_FROM) ||
      (cleanEnv(process.env.BREVO_SENDER_EMAIL)
        ? `"${cleanEnv(process.env.BREVO_SENDER_NAME, 'Indian Railways Level Crossing Platform')}" <${cleanEnv(process.env.BREVO_SENDER_EMAIL)}>`
        : null) ||
      `"Indian Railways Level Crossing Platform" <mirthatechnology1@12614487.brevosend.com>`;

    // Safeguard: Brevo SMTP strictly prohibits spoofing @gmail.com as the From address (causes DMARC bounce/Error).
    // Automatically map unverified gmail address to Brevo verified sending domain:
    if ((process.env.SMTP_HOST || '').includes('brevo.com') && fromAddress.includes('@gmail.com')) {
      fromAddress = fromAddress.replace(/mirthatechnology1@gmail.com|mirtha.technology@gmail.com/g, 'mirthatechnology1@12614487.brevosend.com');
    }

    try {
      const info = await transporter.sendMail({
        from: fromAddress,
        to: cleanEmail,
        subject: options.subject,
        text: options.textContent,
        html: options.htmlContent,
      });

      const isBrevoSmtp = (process.env.SMTP_HOST || '').includes('brevo.com');
      const provider = isBrevoSmtp ? 'BREVO_SMTP' : 'SMTP';

      console.log(`✅ [${provider}] Dispatched email to ${cleanEmail}. Message ID: ${info.messageId}`);
      return {
        success: true,
        provider,
        messageId: info.messageId,
      };
    } catch (err: any) {
      const isBrevoHost = (process.env.SMTP_HOST || '').includes('brevo.com');
      const isTimeout = err?.message?.toLowerCase().includes('timeout') || err?.code === 'ETIMEDOUT';

      // Automatic fallback for cloud hosts (like Render) that block standard port 587
      if (isBrevoHost && isTimeout) {
        console.warn(`⚠️ [SMTP] Port ${process.env.SMTP_PORT || '587'} timed out to Brevo (outbound SMTP is often blocked on cloud hosts like Render). Attempting automatic fallback to Port 2525...`);
        const fallback2525 = getTransporter(2525, false);
        if (fallback2525) {
          try {
            const info2525 = await fallback2525.sendMail({
              from: fromAddress,
              to: cleanEmail,
              subject: options.subject,
              text: options.textContent,
              html: options.htmlContent,
            });
            console.log(`✅ [BREVO_SMTP (Port 2525)] Dispatched email to ${cleanEmail}. Message ID: ${info2525.messageId}`);
            return { success: true, provider: 'BREVO_SMTP', messageId: info2525.messageId };
          } catch (err2525: any) {
            console.warn(`⚠️ [SMTP] Port 2525 fallback failed (${err2525.message}). Attempting SSL Port 465...`);
            const fallback465 = getTransporter(465, true);
            if (fallback465) {
              try {
                const info465 = await fallback465.sendMail({
                  from: fromAddress,
                  to: cleanEmail,
                  subject: options.subject,
                  text: options.textContent,
                  html: options.htmlContent,
                });
                console.log(`✅ [BREVO_SMTP (Port 465)] Dispatched email to ${cleanEmail}. Message ID: ${info465.messageId}`);
                return { success: true, provider: 'BREVO_SMTP', messageId: info465.messageId };
              } catch (err465: any) {
                console.error(`❌ [SMTP ERROR] All SMTP ports (587, 2525, 465) failed. On Render Free Tier, please set BREVO_API_KEY in Render to send via HTTPS Port 443 with 0% chance of block.`);
              }
            }
          }
        }
      }

      console.error(`❌ [SMTP ERROR] Failed sending to ${cleanEmail}:`, err?.message || err);
      return {
        success: false,
        provider: 'SMTP',
        reason: 'DELIVERY_FAILED',
        error: `SMTP delivery failed: ${err?.message || 'Connection refused'}. Tip: Set BREVO_API_KEY in Render to bypass SMTP port blocking.`,
      };
    }
  }

  // 3. Neither configured
  console.warn(`⚠️ [EMAIL SERVICE] Neither BREVO_API_KEY nor SMTP credentials (SMTP_HOST, SMTP_USER, SMTP_PASS) are configured.`);
  return {
    success: false,
    reason: 'SMTP_NOT_CONFIGURED',
    error: 'Email service is awaiting Brevo/SMTP configuration. Please set BREVO_API_KEY or SMTP credentials in .env.',
  };
}

/**
 * Dispatches an Indian Railways official branded HTML verification OTP email
 */
export async function sendEmailOtp(toEmail: string, otp: string, recipientName?: string): Promise<SendEmailResult> {
  const greeting = recipientName ? `Hello ${recipientName},` : 'Hello Official,';

  const htmlContent = `
    <!DOCTYPE html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1.0">
    </head>
    <body style="margin: 0; padding: 20px; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; background-color: #f1f5f9;">
      <div style="max-width: 580px; margin: 0 auto; background-color: #ffffff; border: 1px solid #e2e8f0; border-radius: 12px; overflow: hidden; box-shadow: 0 4px 12px rgba(0,0,0,0.08);">
        <!-- Official Header -->
        <div style="background-color: #003580; padding: 24px; text-align: center; color: #ffffff;">
          <h2 style="margin: 0; font-size: 15px; letter-spacing: 1.5px; text-transform: uppercase; font-weight: 600;">GOVERNMENT OF INDIA • MINISTRY OF RAILWAYS</h2>
          <h1 style="margin: 8px 0 0 0; font-size: 21px; font-weight: 700;">Level Crossing Safety & Operations Platform</h1>
        </div>
        <!-- Indian Tricolor Accent -->
        <div style="height: 4px; background: linear-gradient(90deg, #FF6600 0%, #FFFFFF 50%, #046A38 100%);"></div>

        <!-- Body Content -->
        <div style="padding: 32px 28px; color: #1e293b;">
          <p style="font-size: 16px; font-weight: 600; margin: 0 0 16px 0; color: #0f172a;">${greeting}</p>
          <p style="font-size: 14px; line-height: 1.6; color: #475569; margin: 0 0 24px 0;">
            Your 6-digit One-Time Password (OTP) for authentication and password recovery on the Indian Railways Level Crossing Platform is:
          </p>

          <div style="text-align: center; margin: 32px 0;">
            <div style="display: inline-block; background-color: #f8fafc; border: 2px dashed #003580; padding: 16px 36px; border-radius: 10px;">
              <span style="font-size: 34px; font-weight: 800; letter-spacing: 8px; color: #003580; font-family: 'Courier New', Courier, monospace;">${otp}</span>
            </div>
          </div>

          <div style="background-color: #eff6ff; border-left: 4px solid #3b82f6; padding: 12px 16px; border-radius: 4px; margin-bottom: 24px;">
            <p style="margin: 0; font-size: 13px; color: #1e40af;">
              ⏱️ This verification code is strictly valid for <strong>10 minutes</strong>. Do not share this code with anyone.
            </p>
          </div>

          <p style="font-size: 12px; color: #94a3b8; margin: 0; text-align: center;">
            If you did not initiate this request, please contact your system administrator.
          </p>
        </div>

        <!-- Official Footer -->
        <div style="background-color: #f8fafc; padding: 18px 24px; border-top: 1px solid #e2e8f0; text-align: center; font-size: 12px; color: #64748b;">
          <p style="margin: 0 0 4px 0; font-weight: 600; color: #334155;">Ministry of Railways — Government of India</p>
          <p style="margin: 0; font-size: 11px; color: #94a3b8;">Level Crossing Automated Safety & Monitoring Platform</p>
        </div>
      </div>
    </body>
    </html>
  `;

  return sendEmail({
    toEmail,
    toName: recipientName,
    subject: `[${otp}] Indian Railways LC Platform — Verification Code`,
    textContent: `Your Indian Railways LC Platform verification code is: ${otp}. It is valid for 10 minutes. If you did not initiate this request, please contact your system administrator.`,
    htmlContent,
  });
}

/**
 * Dispatches an Indian Railways official branded Registration Approval email.
 * Note: Sent strictly via Email only (no SMS).
 */
export async function sendRegistrationApprovalEmail(params: {
  toEmail: string;
  recipientName: string;
  roleName?: string;
  department?: string;
  division?: string;
  zone?: string;
}): Promise<SendEmailResult> {
  const { toEmail, recipientName, roleName = 'Officer', department = 'Railway Operations', division = '-', zone = '-' } = params;
  const greeting = recipientName ? `Welcome, ${recipientName}!` : 'Welcome!';

  const htmlContent = `
    <!DOCTYPE html>
    <html>
    <head><meta charset="utf-8"><title>Registration Approved</title></head>
    <body style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; background-color: #f1f5f9; margin: 0; padding: 24px;">
      <div style="max-width: 580px; margin: 0 auto; background-color: #ffffff; border-radius: 12px; overflow: hidden; box-shadow: 0 4px 16px rgba(0,0,0,0.06); border: 1px solid #e2e8f0;">
        <div style="background: linear-gradient(135deg, #003580 0%, #0284c7 100%); padding: 28px 24px; text-align: center; color: #ffffff;">
          <h1 style="margin: 0; font-size: 20px; font-weight: 700; letter-spacing: 0.5px;">INDIAN RAILWAYS</h1>
          <p style="margin: 4px 0 0 0; font-size: 13px; opacity: 0.9; font-weight: 500;">Level Crossing Automated Safety & Monitoring Platform</p>
        </div>
        <div style="padding: 32px 28px; color: #1e293b;">
          <div style="display: inline-block; background-color: #dcfce7; color: #166534; font-weight: bold; font-size: 12px; padding: 4px 12px; border-radius: 20px; margin-bottom: 16px;">
            ✓ REGISTRATION APPROVED
          </div>
          <p style="font-size: 18px; font-weight: 700; margin: 0 0 12px 0; color: #0f172a;">${greeting}</p>
          <p style="font-size: 14px; line-height: 1.6; color: #475569; margin: 0 0 20px 0;">
            Your registration request for the Indian Railways Level Crossing Platform has been <strong>approved</strong>.
          </p>
          <div style="background-color: #f8fafc; border: 1px solid #e2e8f0; border-radius: 8px; padding: 16px; margin-bottom: 24px;">
            <table style="width: 100%; border-collapse: collapse; font-size: 14px;">
              <tr>
                <td style="padding: 8px 0; color: #64748b; font-weight: 500; width: 140px;">Officer Name:</td>
                <td style="padding: 8px 0; color: #0f172a; font-weight: 700;">${recipientName}</td>
              </tr>
              <tr>
                <td style="padding: 8px 0; color: #64748b; font-weight: 500;">Approved Role:</td>
                <td style="padding: 8px 0; color: #003580; font-weight: 700; font-size: 15px;">${roleName}</td>
              </tr>
              ${division && division !== '-' ? `
              <tr>
                <td style="padding: 8px 0; color: #64748b; font-weight: 500;">Division / Zone:</td>
                <td style="padding: 8px 0; color: #0f172a; font-weight: 600;">${division}${zone && zone !== '-' ? ` · ${zone}` : ''}</td>
              </tr>` : ''}
            </table>
          </div>
          <p style="font-size: 14px; line-height: 1.6; color: #475569; margin: 0 0 24px 0;">
            You can now log in to the <strong>LC Platform Mobile Application</strong> using your registered mobile number and password.
          </p>
        </div>
        <div style="background-color: #f8fafc; padding: 18px 24px; border-top: 1px solid #e2e8f0; text-align: center; font-size: 12px; color: #64748b;">
          <p style="margin: 0 0 4px 0; font-weight: 600; color: #334155;">Ministry of Railways — Government of India</p>
          <p style="margin: 0; font-size: 11px; color: #94a3b8;">Level Crossing Automated Safety & Monitoring Platform</p>
        </div>
      </div>
    </body>
    </html>
  `;

  return sendEmail({
    toEmail,
    toName: recipientName,
    subject: `Registration Approved — Indian Railways LC Platform`,
    textContent: `Welcome ${recipientName}! Your registration request for the Indian Railways Level Crossing Platform has been approved as ${roleName}. You can now log in using your registered mobile number and password.`,
    htmlContent,
  });
}

function escapeHtml(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#039;');
}

/**
 * Dispatches an Indian Railways official branded Registration Rejection email.
 * Sent strictly via Email explaining why the request was rejected and inviting fresh registration.
 */
export async function sendRegistrationRejectionEmail(params: {
  toEmail: string;
  recipientName: string;
  rejectionReason: string;
  roleName?: string;
  department?: string;
  division?: string;
  zone?: string;
}): Promise<SendEmailResult> {
  const {
    toEmail,
    recipientName,
    rejectionReason,
    roleName = 'Applicant',
    department = 'Railway Operations',
    division = '-',
    zone = '-',
  } = params;

  const safeName = escapeHtml(recipientName || 'Applicant');
  const safeRole = escapeHtml(roleName || 'Applicant');
  const safeDept = escapeHtml(department || 'Railway Operations');
  const safeReason = escapeHtml(rejectionReason || 'Verification details did not match official records.');
  const safeDivZone = division && division !== '-'
    ? `${escapeHtml(division)}${zone && zone !== '-' ? ` · ${escapeHtml(zone)}` : ''}`
    : (zone && zone !== '-' ? escapeHtml(zone) : '');

  const htmlContent = `
    <!DOCTYPE html>
    <html>
    <head><meta charset="utf-8"><title>Registration Not Approved</title></head>
    <body style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; background-color: #f1f5f9; margin: 0; padding: 24px;">
      <div style="max-width: 580px; margin: 0 auto; background-color: #ffffff; border-radius: 12px; overflow: hidden; box-shadow: 0 4px 16px rgba(0,0,0,0.06); border: 1px solid #e2e8f0;">
        <div style="background: linear-gradient(135deg, #003580 0%, #0284c7 100%); padding: 28px 24px; text-align: center; color: #ffffff;">
          <h1 style="margin: 0; font-size: 20px; font-weight: 700; letter-spacing: 0.5px;">INDIAN RAILWAYS</h1>
          <p style="margin: 4px 0 0 0; font-size: 13px; opacity: 0.9; font-weight: 500;">Level Crossing Automated Safety & Monitoring Platform</p>
        </div>
        <div style="height: 4px; background: linear-gradient(90deg, #FF6600 0%, #FFFFFF 50%, #046A38 100%);"></div>
        <div style="padding: 32px 28px; color: #1e293b;">
          <div style="display: inline-block; background-color: #fee2e2; color: #991b1b; font-weight: bold; font-size: 12px; padding: 4px 12px; border-radius: 20px; margin-bottom: 16px;">
            ✕ REGISTRATION REJECTED
          </div>
          <p style="font-size: 18px; font-weight: 700; margin: 0 0 12px 0; color: #0f172a;">Hello ${safeName},</p>
          <p style="font-size: 14px; line-height: 1.6; color: #475569; margin: 0 0 20px 0;">
            Your recent registration request for the <strong>Indian Railways Level Crossing Platform</strong> was <strong>not approved</strong> and has been closed.
          </p>

          <div style="background-color: #fef2f2; border-left: 4px solid #dc2626; border-radius: 6px; padding: 14px 18px; margin-bottom: 20px;">
            <div style="font-size: 11px; font-weight: 700; text-transform: uppercase; letter-spacing: 0.5px; color: #991b1b; margin-bottom: 6px;">
              Reason for Rejection
            </div>
            <div style="font-size: 14px; font-weight: 600; color: #7f1d1d; line-height: 1.5;">
              ${safeReason}
            </div>
          </div>

          <div style="background-color: #f8fafc; border: 1px solid #e2e8f0; border-radius: 8px; padding: 16px; margin-bottom: 22px;">
            <table style="width: 100%; border-collapse: collapse; font-size: 14px;">
              <tr>
                <td style="padding: 6px 0; color: #64748b; font-weight: 500; width: 150px;">Applicant Name:</td>
                <td style="padding: 6px 0; color: #0f172a; font-weight: 700;">${safeName}</td>
              </tr>
              <tr>
                <td style="padding: 6px 0; color: #64748b; font-weight: 500;">Applied Role:</td>
                <td style="padding: 6px 0; color: #003580; font-weight: 700;">${safeRole}</td>
              </tr>
              <tr>
                <td style="padding: 6px 0; color: #64748b; font-weight: 500;">Department:</td>
                <td style="padding: 6px 0; color: #0f172a; font-weight: 600;">${safeDept}</td>
              </tr>
              ${safeDivZone ? `
              <tr>
                <td style="padding: 6px 0; color: #64748b; font-weight: 500;">Division / Zone:</td>
                <td style="padding: 6px 0; color: #0f172a; font-weight: 600;">${safeDivZone}</td>
              </tr>` : ''}
            </table>
          </div>

          <div style="background-color: #eff6ff; border: 1px solid #bfdbfe; border-radius: 8px; padding: 14px 16px;">
            <p style="margin: 0; font-size: 13.5px; color: #1e40af; line-height: 1.55;">
              <strong>What to do next:</strong> Your previous application record has been cleared. You can now open the <strong>LC Platform Mobile App</strong> (or Web Portal), tap <strong>Register</strong>, and submit a brand-new registration with the corrected details using your mobile number, email address, and Employee ID.
            </p>
          </div>
        </div>
        <div style="background-color: #f8fafc; padding: 18px 24px; border-top: 1px solid #e2e8f0; text-align: center; font-size: 12px; color: #64748b;">
          <p style="margin: 0 0 4px 0; font-weight: 600; color: #334155;">Ministry of Railways — Government of India</p>
          <p style="margin: 0; font-size: 11px; color: #94a3b8;">Level Crossing Automated Safety & Monitoring Platform</p>
        </div>
      </div>
    </body>
    </html>
  `;

  return sendEmail({
    toEmail,
    toName: recipientName,
    subject: `Registration Rejected — Action Required | Indian Railways LC Platform`,
    textContent: `Hello ${recipientName}, your registration request for ${roleName} on the Indian Railways Level Crossing Platform was rejected. Reason: ${rejectionReason}. Your previous application has been cleared so you may open the app and register fresh with corrected details.`,
    htmlContent,
  });
}

/**
 * Dispatches an Indian Railways official branded Gate State Alert email (OPEN / CLOSED)
 */
export async function sendGateStateEmail(params: {
  toEmail: string;
  toName: string;
  lcNumber: string;
  masterLabel?: string | null;
  locationName?: string | null;
  zone?: string | null;
  division?: string | null;
  status: 'OPEN' | 'CLOSED';
  timestampStr: string;
  scopeGroupName?: string;
}): Promise<SendEmailResult> {
  const {
    toEmail,
    toName,
    lcNumber,
    masterLabel,
    locationName = 'N/A',
    zone,
    division,
    status,
    timestampStr,
  } = params;

  const effectiveZone = zone?.trim() || 'Indian Railways';
  const effectiveDivision = division?.trim() || 'Operations';
  const isOpen = status === 'OPEN';
  const statusColor = isOpen ? '#DC2626' : '#166534';
  const statusBg = isOpen ? '#FEF2F2' : '#F0FDF4';
  const statusBorder = isOpen ? '#EF4444' : '#22C55E';
  const statusText = isOpen ? 'GATE OPEN' : 'GATE CLOSED';

  const advisoryBox = isOpen
    ? `
      <div style="background-color: #FEF2F2; border-left: 4px solid #DC2626; padding: 14px 18px; border-radius: 6px; margin: 24px 0;">
        <h4 style="margin: 0 0 4px 0; color: #991B1B; font-size: 14px;">⚠️ SAFETY ADVISORY — ROAD TRAFFIC PASSAGE ACTIVE</h4>
        <p style="margin: 0; font-size: 13px; color: #B91C1C; line-height: 1.5;">
          The boom barrier is raised.
        </p>
      </div>
    `
    : `
      <div style="background-color: #F0FDF4; border-left: 4px solid #16A34A; padding: 14px 18px; border-radius: 6px; margin: 24px 0;">
        <h4 style="margin: 0 0 4px 0; color: #166534; font-size: 14px;">✅ SAFETY CONFIRMATION — TRACKS SECURED</h4>
        <p style="margin: 0; font-size: 13px; color: #15803D; line-height: 1.5;">
          The boom barrier is fully lowered and locked.
        </p>
      </div>
    `;

  const htmlContent = `
    <!DOCTYPE html>
    <html>
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1.0">
    </head>
    <body style="margin: 0; padding: 20px; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif; background-color: #f1f5f9;">
      <div style="max-width: 600px; margin: 0 auto; background-color: #ffffff; border: 1px solid #e2e8f0; border-radius: 12px; overflow: hidden; box-shadow: 0 4px 12px rgba(0,0,0,0.08);">
        <!-- Top Navy Header -->
        <div style="background-color: #003580; padding: 22px; text-align: center; color: #ffffff;">
          <h2 style="margin: 0; font-size: 14px; letter-spacing: 1.5px; text-transform: uppercase; font-weight: 600;">GOVERNMENT OF INDIA • MINISTRY OF RAILWAYS</h2>
          <h1 style="margin: 6px 0 0 0; font-size: 20px; font-weight: 700;">Level Crossing Operational Alert</h1>
        </div>
        <!-- Indian Tricolor Ribbon -->
        <div style="height: 4px; background: linear-gradient(90deg, #FF6600 0%, #FFFFFF 50%, #046A38 100%);"></div>

        <!-- Main Content -->
        <div style="padding: 28px 24px; color: #1e293b;">
          <p style="font-size: 15px; margin: 0 0 16px 0;">Dear Official <strong>${toName}</strong>,</p>
          <p style="font-size: 14px; color: #475569; margin: 0 0 20px 0; line-height: 1.5;">
            An automated state transition has been detected at your assigned Level Crossing in <strong>${effectiveZone}</strong>:-
          </p>

          <!-- Status Highlight Card -->
          <div style="background-color: ${statusBg}; border: 2px solid ${statusBorder}; border-radius: 10px; padding: 18px; text-align: center; margin: 20px 0;">
            <span style="display: inline-block; background-color: ${statusColor}; color: #ffffff; font-weight: 800; font-size: 18px; letter-spacing: 1.5px; padding: 8px 26px; border-radius: 9999px; text-transform: uppercase;">
              ${statusText}
            </span>
          </div>

          <!-- Gate Specification Table -->
          <table style="width: 100%; border-collapse: collapse; margin: 24px 0; font-size: 13px;">
            <tbody>
              <tr style="border-bottom: 1px solid #f1f5f9;">
                <td style="padding: 10px 12px; font-weight: 600; color: #64748b; width: 40%;">LC Gate Identification:</td>
                <td style="padding: 10px 12px; font-weight: 700; color: #003580; font-size: 15px;">${lcNumber}</td>
              </tr>
              ${masterLabel ? `
              <tr style="border-bottom: 1px solid #f1f5f9; background-color: #f8fafc;">
                <td style="padding: 10px 12px; font-weight: 600; color: #64748b;">Master Unit:</td>
                <td style="padding: 10px 12px; font-weight: 700; color: #0369a1;">${escapeHtml(masterLabel)}</td>
              </tr>` : ''}
              <tr style="border-bottom: 1px solid #f1f5f9; background-color: #f8fafc;">
                <td style="padding: 10px 12px; font-weight: 600; color: #64748b;">Location Name:</td>
                <td style="padding: 10px 12px; font-weight: 600; color: #1e293b;">${locationName || 'N/A'}</td>
              </tr>
              <tr style="border-bottom: 1px solid #f1f5f9;">
                <td style="padding: 10px 12px; font-weight: 600; color: #64748b;">Zone / Division:</td>
                <td style="padding: 10px 12px; font-weight: 600; color: #1e293b;">${effectiveZone} / ${effectiveDivision}</td>
              </tr>
              <tr style="background-color: #f8fafc;">
                <td style="padding: 10px 12px; font-weight: 600; color: #64748b;">Timestamp (IST):</td>
                <td style="padding: 10px 12px; font-weight: 700; color: #0f172a;">${timestampStr}</td>
              </tr>
            </tbody>
          </table>

          ${advisoryBox}

          <p style="font-size: 12px; color: #94a3b8; margin: 24px 0 0 0; text-align: center;">
            You received this automated transmission because your official email is authorized for <strong>${effectiveZone}</strong> alerts.
          </p>
        </div>

        <!-- Official Footer -->
        <div style="background-color: #f8fafc; padding: 18px 24px; border-top: 1px solid #e2e8f0; text-align: center; font-size: 12px; color: #64748b;">
          <p style="margin: 0 0 4px 0; font-weight: 600; color: #334155;">Ministry of Railways — Government of India</p>
          <p style="margin: 0; font-size: 11px; color: #94a3b8;">Automated Level Crossing Safety Monitoring System</p>
        </div>
      </div>
    </body>
    </html>
  `;

  const subjectPrefix = isOpen ? '⚠️ [ALERT - GATE OPEN]' : '🔒 [ALERT - GATE CLOSED]';
  const subjectUnit = masterLabel ? ` (${masterLabel})` : '';
  const subject = `${subjectPrefix} Level Crossing ${lcNumber}${subjectUnit} is now ${status} (${timestampStr})`;
  const textContent = `Indian Railways Alert: Level Crossing ${lcNumber}${subjectUnit} (${locationName}) transitioned to ${status} in ${effectiveZone} at ${timestampStr} IST.`;

  return sendEmail({
    toEmail,
    toName,
    subject,
    textContent,
    htmlContent,
  });
}

export interface GateEmailAlertOptions {
  deviceId?: number | null;
  gateId?: number | null;
  masterId?: number | null;
  masterSerial?: string | null;
  thingName: string;
  serialNumber?: string | null;
  newState: 'OPEN' | 'CLOSED';
  timestamp?: Date;
}

/**
 * Resolves all APPROVED users mapped to this LC Gate with valid email addresses.
 * Dispatches branded Brevo email alerts and records an audit log.
 */
export async function checkAndDispatchGateStateEmailAlert(options: GateEmailAlertOptions) {
  // Gate state transition emails are currently disabled (reserved for other notification types)
  return { dispatched: 0, reason: 'GATE_STATE_EMAILS_DISABLED', results: [] };
}

export async function checkAndDispatchGateStateEmailAlert_Disabled(options: GateEmailAlertOptions) {
  const { deviceId, gateId, masterId, masterSerial, thingName, newState, timestamp = new Date() } = options;

  if (newState !== 'OPEN') {
    return { dispatched: 0, reason: 'CLOSED_NOTIFICATIONS_DISABLED' };
  }

  console.log(`✉️ [GATE STATE EMAIL ALERT] Evaluating email alert: Device "${thingName}" -> Status: ${newState}`);

  // 1. Resolve LC Gate strictly from explicit assignment (no fuzzy fallback guessing)
  let resolvedGateId = gateId ?? null;
  let resolvedMasterId = masterId ?? null;
  let resolvedMasterSerial = masterSerial ?? null;

  if (!resolvedGateId) {
    const foundDev = await prisma.deviceRegistry.findFirst({
      where: deviceId ? { id: deviceId } : { thingName },
      select: {
        gateId: true,
        masterId: true,
        master: { select: { serialNumber: true } },
      },
    });
    if (foundDev?.gateId) resolvedGateId = foundDev.gateId;
    if (!resolvedMasterId && foundDev?.masterId) resolvedMasterId = foundDev.masterId;
    if (!resolvedMasterSerial && foundDev?.master?.serialNumber) resolvedMasterSerial = foundDev.master.serialNumber;
  }

  if (!resolvedGateId) {
    return { dispatched: 0, reason: 'DEVICE_UNASSIGNED' };
  }

  const gate = await prisma.lCGate.findUnique({
    where: { id: resolvedGateId },
    include: { masters: { select: { id: true, serialNumber: true, masterSequence: true } } },
  });

  if (!gate) {
    return { dispatched: 0, reason: 'GATE_NOT_FOUND' };
  }

  let masterLabel: string | null = null;
  if (gate.masters.length > 1 && resolvedMasterId) {
    const m = gate.masters.find(x => x.id === resolvedMasterId);
    const seq = m?.masterSequence;
    const ser = resolvedMasterSerial || m?.serialNumber;
    if (ser) masterLabel = seq ? `Master ${seq} (${ser})` : ser;
  }

  const effectiveGateId = gate.id;
  const effectiveLcNumber = gate.lcNumber;
  const dateTimeStr = formatIstDateTime(timestamp);

  // 2. Resolve authorized email recipients using Indian Railways hierarchy
  const recipientsData = await resolveGateAlertRecipients(effectiveGateId, prisma);

  const emailRecipients = recipientsData?.emailRecipients || [];

  if (emailRecipients.length === 0) {
    console.log(`⚠️ [GATE STATE EMAIL ALERT] No eligible APPROVED users with valid email found for gate ${effectiveLcNumber}.`);
    return { dispatched: 0, reason: 'NO_ELIGIBLE_APPROVED_USERS' };
  }

  console.log(`🔔 [GATE STATE EMAIL ALERT] Found ${emailRecipients.length} authorized email recipient(s) across Railway Hierarchy.`);
  // 5. Dispatch email to each authorized recipient
  const results = [];

  for (const recipient of emailRecipients) {
    try {
      const emailResult = await sendGateStateEmail({
        toEmail: recipient.email,
        toName: recipient.fullName,
        lcNumber: effectiveLcNumber,
        masterLabel,
        locationName: gate?.locationName || null,
        zone: gate?.zone || 'Indian Railways',
        division: gate?.division || 'Operations',
        status: newState,
        timestampStr: dateTimeStr,
        scopeGroupName: undefined,
      });

      // Record in GateStateAlertLog table for audit trail
      await prisma.gateStateAlertLog
        .create({
          data: {
            gateId: effectiveGateId,
            lcNumber: effectiveLcNumber,
            status: newState,
            recipientMobile: recipient.email,
            recipientName: recipient.fullName,
            scopeGroupId: null,
            message: `[BREVO EMAIL ALERT] Gate ${effectiveLcNumber}${masterLabel ? ` (${masterLabel})` : ''} status changed to ${newState}`,
            provider: emailResult.provider || 'BREVO_API',
            statusResult: emailResult.success ? 'SENT' : 'FAILED',
            details: `Email: ${recipient.email} | Result: ${emailResult.messageId || emailResult.error || 'OK'}`,
            sentAt: new Date(),
          },
        })
        .catch((err) => console.error('Failed to log gate state email alert to database:', err));

      results.push({
        user: recipient.fullName,
        email: recipient.email,
        designation: recipient.designation,
        department: recipient.department,
        reason: recipient.reason,
        scopeGroup: null,
        ...emailResult,
      });
    } catch (err: any) {
      console.error(`❌ [GATE STATE EMAIL ALERT] Failed dispatch to ${recipient.email}:`, err);
    }
  }

  return {
    dispatched: results.length,
    lcNumber: effectiveLcNumber,
    newState,
    timestamp: dateTimeStr,
    results,
  };
}

/**
 * P1 (CRITICAL) — Device Offline Email Alert.
 * Sent STRICTLY to System Admin (Developer role / user id 1) ONLY when hardware goes OFFLINE (> 65m).
 */
export async function dispatchDeviceOfflineAdminEmails(devices: Array<{
  id: number;
  thingName: string;
  lastSeenAt?: Date | null;
  gate?: { lcNumber: string; locationName?: string | null; zone?: string | null; division?: string | null } | null;
  master?: { serialNumber?: string | null } | null;
}>) {
  if (!devices || devices.length === 0) return { dispatched: 0 };

  const adminUsers = await prisma.user.findMany({
    where: {
      status: 'APPROVED',
      OR: [{ roleId: 1 }, { role: { name: 'Developer' } }],
    },
    select: { id: true, fullName: true, email: true },
  });

  const validAdmins = adminUsers.filter((u) => isValidEmail(u.email || ''));
  if (validAdmins.length === 0) {
    console.warn('⚠️ [OFFLINE ADMIN ALERT] No approved Developer / System Admin with valid email found.');
    return { dispatched: 0 };
  }

  let sentCount = 0;
  const nowStr = formatIstDateTime(new Date());

  for (const dev of devices) {
    const unitLabel = dev.master?.serialNumber || dev.thingName;
    const gateLabel = dev.gate?.lcNumber ? `Gate ${dev.gate.lcNumber}${dev.gate.locationName ? ` (${dev.gate.locationName})` : ''}` : 'Unassigned Gate';
    const lastSeenStr = dev.lastSeenAt ? formatIstDateTime(new Date(dev.lastSeenAt)) + ' IST' : 'Never reported';
    const subject = `🔴 [CRITICAL - HARDWARE OFFLINE] ${unitLabel} at ${dev.gate?.lcNumber || 'Inventory'} (> 65m silent)`;

    const htmlContent = `
      <!DOCTYPE html>
      <html>
      <body style="margin: 0; padding: 20px; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Arial, sans-serif; background-color: #f1f5f9;">
        <div style="max-width: 580px; margin: 0 auto; background: #ffffff; border: 1px solid #fecaca; border-radius: 12px; overflow: hidden;">
          <div style="background-color: #991b1b; padding: 20px 24px; color: #ffffff;">
            <div style="font-size: 11px; font-weight: 800; letter-spacing: 1px; text-transform: uppercase; opacity: 0.9;">P1 CRITICAL • SYSTEM ADMIN ONLY</div>
            <h1 style="margin: 6px 0 0; font-size: 19px; font-weight: 700;">Hardware Offline Alert (&gt; 65 Minutes)</h1>
          </div>
          <div style="padding: 24px; color: #1e293b;">
            <p style="margin: 0 0 16px; font-size: 14px; color: #475569;">
              Master Controller / AWS IoT Thing <strong>${escapeHtml(unitLabel)}</strong> stopped reporting telemetry for over 65 minutes and is now marked <strong>OFFLINE</strong>.
            </p>
            <table style="width: 100%; border-collapse: collapse; font-size: 13px; background: #fef2f2; border-radius: 8px; overflow: hidden;">
              <tr><td style="padding: 9px 12px; color: #7f1d1d; font-weight: 600; width: 42%;">Hardware Unit:</td><td style="padding: 9px 12px; font-weight: 700; color: #0f172a;">${escapeHtml(unitLabel)} (${escapeHtml(dev.thingName)})</td></tr>
              <tr><td style="padding: 9px 12px; color: #7f1d1d; font-weight: 600;">LC Gate:</td><td style="padding: 9px 12px; font-weight: 700; color: #0f172a;">${escapeHtml(gateLabel)}</td></tr>
              <tr><td style="padding: 9px 12px; color: #7f1d1d; font-weight: 600;">Last Packet (IST):</td><td style="padding: 9px 12px; color: #0f172a;">${escapeHtml(lastSeenStr)}</td></tr>
              <tr><td style="padding: 9px 12px; color: #7f1d1d; font-weight: 600;">Detected At (IST):</td><td style="padding: 9px 12px; color: #0f172a;">${escapeHtml(nowStr)} IST</td></tr>
            </table>
          </div>
          <div style="background: #f8fafc; padding: 14px 24px; border-top: 1px solid #e2e8f0; text-align: center; font-size: 11px; color: #64748b;">
            Indian Railways Level Crossing Safety Platform — Automated System Admin Alert
          </div>
        </div>
      </body>
      </html>
    `;

    const textContent = `CRITICAL ALERT (System Admin Only): Hardware ${unitLabel} (${dev.thingName}) at ${gateLabel} went OFFLINE (>65m silent). Last packet: ${lastSeenStr}.`;

    for (const admin of validAdmins) {
      const res = await sendEmail({
        toEmail: admin.email,
        toName: admin.fullName || 'System Admin',
        subject,
        textContent,
        htmlContent,
      });
      if (res.success) sentCount++;
    }
  }

  return { dispatched: sentCount };
}

/**
 * P2 (HIGH) — New User Registration Email Alert to Authorized Approvers.
 * Dispatched to every approved superior who can approve this request (+ System Admin / Developer).
 */
export async function dispatchNewRegistrationApproverEmails(params: {
  request: any;
  applicantName: string;
  requestedRole: string;
  department?: string | null;
  zone?: string | null;
  division?: string | null;
}) {
  const { request, applicantName, requestedRole, department, zone, division } = params;
  const approvers = await resolveRegistrationApprovers(request, prisma);
  if (approvers.length === 0) {
    console.warn(`⚠️ [REGISTRATION APPROVER EMAIL] No eligible approver with valid email for request #${request.id}.`);
    return { dispatched: 0 };
  }

  const submittedAtStr = formatIstDateTime(request.createdAt ? new Date(request.createdAt) : new Date());
  const safeApplicant = escapeHtml(applicantName || 'New Applicant');
  const safeRole = escapeHtml(requestedRole || 'Railway Official');
  const safeDept = escapeHtml(department || 'Railway Operations');
  const jurisdiction = [division, zone].filter(Boolean).join(' · ') || 'Platform-wide';
  const safeJurisdiction = escapeHtml(jurisdiction);

  const subject = `🟠 [APPROVAL REQUIRED] New Registration Request: ${applicantName} (${requestedRole})`;
  const htmlContent = `
    <!DOCTYPE html>
    <html>
    <body style="margin: 0; padding: 20px; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Arial, sans-serif; background-color: #f1f5f9;">
      <div style="max-width: 580px; margin: 0 auto; background: #ffffff; border: 1px solid #fde68a; border-radius: 12px; overflow: hidden;">
        <div style="background-color: #003580; padding: 22px 24px; color: #ffffff;">
          <div style="font-size: 11px; font-weight: 800; letter-spacing: 1px; color: #fde68a; text-transform: uppercase;">P2 HIGH • APPROVAL REQUIRED</div>
          <h1 style="margin: 6px 0 0; font-size: 19px; font-weight: 700;">New Employee Registration Request</h1>
        </div>
        <div style="padding: 24px; color: #1e293b;">
          <p style="margin: 0 0 16px; font-size: 14px; color: #475569;">
            A new railway user has submitted a verified registration request requiring your review and approval in the <strong>LC Platform</strong>:
          </p>
          <table style="width: 100%; border-collapse: collapse; font-size: 13px; background: #fffbeb; border-radius: 8px; overflow: hidden;">
            <tr><td style="padding: 9px 12px; color: #92400e; font-weight: 600; width: 40%;">Applicant Name:</td><td style="padding: 9px 12px; font-weight: 700; color: #0f172a;">${safeApplicant}</td></tr>
            <tr><td style="padding: 9px 12px; color: #92400e; font-weight: 600;">Requested Role:</td><td style="padding: 9px 12px; font-weight: 700; color: #003580;">${safeRole}</td></tr>
            <tr><td style="padding: 9px 12px; color: #92400e; font-weight: 600;">Department:</td><td style="padding: 9px 12px; color: #0f172a;">${safeDept}</td></tr>
            <tr><td style="padding: 9px 12px; color: #92400e; font-weight: 600;">Zone / Division:</td><td style="padding: 9px 12px; color: #0f172a;">${safeJurisdiction}</td></tr>
            <tr><td style="padding: 9px 12px; color: #92400e; font-weight: 600;">Submitted (IST):</td><td style="padding: 9px 12px; color: #0f172a;">${escapeHtml(submittedAtStr)} IST</td></tr>
          </table>
          <p style="margin: 18px 0 0; font-size: 13px; color: #475569;">
            Please open <strong>User Management</strong> in the LC Platform App or Web Portal to approve or reject this request.
          </p>
        </div>
        <div style="background: #f8fafc; padding: 14px 24px; border-top: 1px solid #e2e8f0; text-align: center; font-size: 11px; color: #64748b;">
          Ministry of Railways — Level Crossing Safety & Monitoring Platform
        </div>
      </div>
    </body>
    </html>
  `;

  let sentCount = 0;
  const textContent = `New Registration Request: ${applicantName} applied for ${requestedRole} (${department || 'Railway Operations'}, ${jurisdiction}) at ${submittedAtStr} IST. Please review in User Management.`;

  for (const approver of approvers) {
    const res = await sendEmail({
      toEmail: approver.email,
      toName: approver.fullName,
      subject,
      textContent,
      htmlContent,
    });
    if (res.success) sentCount++;
  }

  console.log(`✉️ [REGISTRATION APPROVER EMAIL] Notified ${sentCount}/${approvers.length} authorized approver(s) for request #${request.id}.`);
  return { dispatched: sentCount, totalApprovers: approvers.length };
}


export interface DutyRosterEmailParams {
  toEmail: string;
  recipientName: string;
  gateNumber: string;
  stationName: string;
  shiftName: string;
  startTime: string;
  endTime: string;
  date: string;
  restkeeperName?: string;
  pmeStatusText?: string;
  rcStatusText?: string;
}

export async function sendDutyRosterEmail(params: DutyRosterEmailParams): Promise<SendEmailResult> {
  const subject = `[DUTY ROSTER] Assigned to ${params.gateNumber} (${params.shiftName}) on ${params.date}`;
  const textContent = `Dear ${params.recipientName}, you are assigned for duty at ${params.gateNumber} (${params.stationName}) for ${params.shiftName} (${params.startTime} - ${params.endTime}) on ${params.date}. Please report on time.`;
  const htmlContent = `
<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <style>
    body { font-family: 'Segoe UI', Arial, sans-serif; background-color: #f8fafc; color: #1e293b; margin: 0; padding: 20px; }
    .card { background-color: #ffffff; max-width: 600px; margin: 0 auto; border-radius: 12px; border: 1px solid #e2e8f0; overflow: hidden; box-shadow: 0 4px 6px -1px rgba(0,0,0,0.05); }
    .header { background: linear-gradient(135deg, #0b3c7a 0%, #0e9aa7 100%); color: #ffffff; padding: 24px; text-align: center; }
    .header h1 { margin: 0; font-size: 20px; letter-spacing: 0.5px; }
    .header p { margin: 6px 0 0; font-size: 13px; opacity: 0.9; }
    .content { padding: 24px; }
    .greeting { font-size: 15px; font-weight: 600; margin-bottom: 16px; color: #0f172a; }
    .details-box { background-color: #f1f5f9; border-radius: 8px; padding: 16px; margin: 16px 0; border-left: 4px solid #0b3c7a; }
    .detail-row { display: flex; justify-content: space-between; padding: 6px 0; border-bottom: 1px solid #e2e8f0; font-size: 13.5px; }
    .detail-row:last-child { border-bottom: none; }
    .detail-label { color: #64748b; font-weight: 600; }
    .detail-value { color: #0f172a; font-weight: bold; }
    .shift-highlight { background-color: #eff6ff; border: 1px solid #bfdbfe; color: #1d4ed8; padding: 12px; border-radius: 8px; text-align: center; font-size: 15px; font-weight: bold; margin: 16px 0; }
    .footer { background-color: #f8fafc; padding: 16px 24px; font-size: 11.5px; color: #94a3b8; text-align: center; border-top: 1px solid #e2e8f0; }
  </style>
</head>
<body>
  <div class="card">
    <div class="header">
      <h1>INDIAN RAILWAYS LC MONITORING</h1>
      <p>Official Gate Duty Roster Notification</p>
    </div>
    <div class="content">
      <div class="greeting">Dear ${params.recipientName},</div>
      <p style="font-size: 13.5px; line-height: 1.5; color: #334155;">
        You have been allocated for duty by the Restkeeper for the following Level Crossing shift. Please review your duty details below and ensure timely reporting.
      </p>
      
      <div class="shift-highlight">
        🚦 ${params.gateNumber} &bull; ${params.shiftName} (${params.startTime} - ${params.endTime})
      </div>

      <div class="details-box">
        <div class="detail-row">
          <span class="detail-label">Duty Date:</span>
          <span class="detail-value">${params.date}</span>
        </div>
        <div class="detail-row">
          <span class="detail-label">Level Crossing:</span>
          <span class="detail-value">${params.gateNumber}</span>
        </div>
        <div class="detail-row">
          <span class="detail-label">Station Jurisdiction:</span>
          <span class="detail-value">${params.stationName}</span>
        </div>
        <div class="detail-row">
          <span class="detail-label">Shift Name:</span>
          <span class="detail-value">${params.shiftName}</span>
        </div>
        <div class="detail-row">
          <span class="detail-label">Shift Hours:</span>
          <span class="detail-value">${params.startTime} to ${params.endTime}</span>
        </div>
        ${params.restkeeperName ? `
        <div class="detail-row">
          <span class="detail-label">Rostered By:</span>
          <span class="detail-value">${params.restkeeperName} (Restkeeper)</span>
        </div>` : ''}
      </div>

      <p style="font-size: 12.5px; color: #64748b; margin-top: 16px; line-height: 1.4;">
        ⚠️ <strong>Safety Notice:</strong> Ensure full exchange of Private Numbers (PN) with the Station Master. Verify boom clearance, warning bell audio, and road signals at shift commencement.
      </p>
    </div>
    <div class="footer">
      Automated dispatch from Indian Railways LC Platform &bull; Do not reply to this email.
    </div>
  </div>
</body>
</html>
  `;

  return sendEmail({
    toEmail: params.toEmail,
    toName: params.recipientName,
    subject,
    textContent,
    htmlContent,
  });
}
