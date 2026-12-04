import crypto from 'crypto';
import { Request, Response, NextFunction } from 'express';

interface RateLimitEntry {
  count: number;
  resetAt: number;
}

export interface RateLimiterOptions {
  windowMs: number;
  max: number;
  keyPrefix: string;
  message?: string;
  skip?: (req: Request) => boolean;
}

const MAX_STORE_ENTRIES = 20000;

/**
 * Lightweight fixed-window in-memory rate limiter middleware.
 * Sets standard RateLimit-* headers and returns 429 Too Many Requests when exceeded.
 */
export function createRateLimiter(options: RateLimiterOptions) {
  const { windowMs, max, keyPrefix, message, skip } = options;
  const store = new Map<string, RateLimitEntry>();

  const cleanupTimer = setInterval(() => {
    const now = Date.now();
    for (const [key, entry] of store.entries()) {
      if (entry.resetAt <= now) {
        store.delete(key);
      }
    }
  }, Math.min(windowMs, 60_000));
  if (typeof cleanupTimer.unref === 'function') {
    cleanupTimer.unref();
  }

  return (req: Request, res: Response, next: NextFunction) => {
    if (req.method === 'OPTIONS' || (skip && skip(req))) {
      return next();
    }

    const now = Date.now();
    const clientIp = req.ip || req.socket?.remoteAddress || 'unknown';
    const bucketKey = `${keyPrefix}:${clientIp}`;

    let entry = store.get(bucketKey);
    if (!entry || entry.resetAt <= now) {
      if (store.size >= MAX_STORE_ENTRIES) {
        const firstKey = store.keys().next().value;
        if (firstKey !== undefined) store.delete(firstKey);
      }
      entry = { count: 0, resetAt: now + windowMs };
      store.set(bucketKey, entry);
    }

    entry.count += 1;
    const remaining = Math.max(0, max - entry.count);
    const resetSeconds = Math.max(1, Math.ceil((entry.resetAt - now) / 1000));

    res.setHeader('RateLimit-Limit', String(max));
    res.setHeader('RateLimit-Remaining', String(remaining));
    res.setHeader('RateLimit-Reset', String(resetSeconds));

    if (entry.count > max) {
      res.setHeader('Retry-After', String(resetSeconds));
      return res.status(429).json({
        error: message || 'Too many requests. Please try again shortly.',
        retryAfterSeconds: resetSeconds,
      });
    }

    return next();
  };
}

/**
 * Skips general API throttling for verified AWS IoT webhook/telemetry forwarders.
 */
export function hasValidIngestSecretHeader(req: Request): boolean {
  const configured = (process.env.IOT_WEBHOOK_SECRET || '').trim();
  const headerVal = req.headers['x-ingest-secret'];
  const provided = Array.isArray(headerVal) ? (headerVal[0] || '') : (headerVal || '');
  if (!configured || !provided) return false;
  const expectedBuf = Buffer.from(configured, 'utf8');
  const actualBuf = Buffer.from(String(provided), 'utf8');
  return expectedBuf.length === actualBuf.length && crypto.timingSafeEqual(expectedBuf, actualBuf);
}
