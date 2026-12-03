#!/usr/bin/env python3
import os
import json
import time
import signal
import errno
import threading
import asyncio
from datetime import datetime, timezone
from zoneinfo import ZoneInfo
import logging

from clickhouse_connect import get_client

# === Logging setup ===
logging.basicConfig(level=logging.INFO, format='[%(levelname)s] %(asctime)s %(message)s')
logger = logging.getLogger(__name__)

# === Configuration ===
LOG_FILE = os.getenv('LOG_FILE', '/data/caddy/logs/web.log')
CH_URL = os.getenv('CLICKHOUSE_URL', 'http://clickhouse:8123')
CH_USER = os.getenv('CLICKHOUSE_USER', 'default')
CH_PASS = os.getenv('CLICKHOUSE_PASSWORD', '')
CH_DB = os.getenv('CLICKHOUSE_DATABASE', 'logs')
CH_TABLE = os.getenv('CLICKHOUSE_TABLE', 'caddy_requests')
BATCH_SIZE = int(os.getenv('BATCH_SIZE', '1000'))
FLUSH_INTERVAL = float(os.getenv('FLUSH_INTERVAL_SEC', '30'))
TZ = ZoneInfo(os.getenv('TZ', 'UTC'))

# Columns in ClickHouse order
COLUMNS = [
    'ts', 'level', 'logger', 'msg',
    'remote_ip', 'remote_port', 'method', 'host', 'uri',
    'status', 'duration_ms', 'bytes_sent',
    'user_agent', 'country', 'err_id', 'err_trace'
]

# Shutdown event
stop_event = threading.Event()


def create_ch_client():
    secure = CH_URL.startswith('https')
    parts = CH_URL.split('://')[-1].split(':')
    host = parts[0]
    port = int(parts[1]) if len(parts) > 1 else 8123
    logger.debug("Creating ClickHouse client to %s:%d (secure=%s)", host, port, secure)
    return get_client(host=host, port=port, username=CH_USER, password=CH_PASS, database=CH_DB, secure=secure)


def ensure_schema():
    """Create the log table and apply its 120-day retention policy."""
    # Connect without specifying database to create it
    secure = CH_URL.startswith('https')
    parts = CH_URL.split('://')[-1].split(':')
    host = parts[0]
    port = int(parts[1]) if len(parts) > 1 else 8123
    c = get_client(host=host, port=port, username=CH_USER, password=CH_PASS, secure=secure)
    c.command(f'CREATE DATABASE IF NOT EXISTS {CH_DB}')
    logger.info("Ensured database %s exists", CH_DB)
    c.command(f'''
        CREATE TABLE IF NOT EXISTS {CH_DB}.{CH_TABLE} (
            ts DateTime,
            level String,
            logger String,
            msg String,
            remote_ip String,
            remote_port UInt32,
            method String,
            host String,
            uri String,
            status UInt16,
            duration_ms Float64,
            bytes_sent UInt64,
            user_agent String,
            country String,
            err_id String,
            err_trace String
        ) ENGINE = MergeTree()
        ORDER BY (host, ts)
        TTL ts + INTERVAL 120 DAY DELETE
    ''')
    logger.info("Ensured table %s.%s exists", CH_DB, CH_TABLE)

    # CREATE IF NOT EXISTS does not update tables created before this policy.
    # Compare ClickHouse's normalized TTL to avoid materializing it on every restart.
    schema = c.query(f'SHOW CREATE TABLE {CH_DB}.{CH_TABLE}').result_rows[0][0]
    ttl = 'TTL ts + toIntervalDay(120)'
    if not any(line.strip() in (ttl, f'{ttl} DELETE') for line in schema.splitlines()):
        c.command(f'ALTER TABLE {CH_DB}.{CH_TABLE} MODIFY TTL ts + INTERVAL 120 DAY DELETE')
        logger.info("Applied 120-day retention to %s.%s", CH_DB, CH_TABLE)


def get_last_timestamp():
    client = create_ch_client()
    q = f"SELECT max(ts) FROM {CH_DB}.{CH_TABLE}"
    logger.debug("Querying last timestamp with: %s", q)
    res = client.query(q)
    rows = getattr(res, 'result_rows', None)
    if rows and rows[0][0] is not None:
        val = rows[0][0]
        try:
            ts = val.timestamp() if hasattr(val, 'timestamp') else float(val)
            logger.info("Last timestamp in ClickHouse: %s", ts)
            return ts
        except Exception as e:
            logger.error("Failed to parse max(ts) result '%s': %s", val, e)
    logger.info("No existing timestamp found, starting from 0")
    return 0.0


def find_start_offset(path, last_ts):
    logger.debug("Finding start offset in %s for ts > %s", path, last_ts)
    with open(path, 'r', encoding='utf-8', errors='ignore') as f:
        f.seek(0, os.SEEK_END)
        file_size = f.tell()
        low, high, best = 0, file_size, 0
        while low < high:
            mid = (low + high) // 2
            f.seek(mid, os.SEEK_SET)
            f.readline()  # skip partial
            pos = f.tell()
            line = f.readline()
            if not line:
                high = mid
                continue
            try:
                rec = json.loads(line)
                ts_val = float(rec.get('ts', 0.0))
            except Exception:
                low = pos + len(line)
                continue
            if ts_val <= last_ts:
                best = pos + len(line)
                low = best
            else:
                high = mid
        logger.info("Determined start offset: %d", best)
        return best


def to_datetime(ts_float):
    dt_utc = datetime.fromtimestamp(ts_float, tz=timezone.utc)
    return dt_utc.astimezone(TZ)


def extract_first(hdrs, key):
    v = hdrs.get(key)
    if isinstance(v, list):
        return v[0]
    if isinstance(v, str):
        return v
    return ''


def transform(rec):
    logger.debug("Transforming record with ts=%s, logger=%s", rec.get('ts'), rec.get('logger'))
    request = rec.get('request', {}) or {}
    headers = request.get('headers', {}) or {}
    try:
        ts_dt = to_datetime(float(rec.get('ts', 0.0)))
    except Exception:
        ts_dt = datetime.now(TZ)
    duration = rec.get('duration')
    duration_ms = float(duration) * 1000.0 if duration is not None else float(rec.get('duration_ms', 0))
    row = (
        ts_dt,
        str(rec.get('level', '')),
        str(rec.get('logger', '')),
        str(rec.get('msg', '')),
        # Prioritize client_ip (real IP resolved by trusted_proxies) over remote_ip (Cloudflare node IP)
        str(request.get('client_ip') or request.get('remote_ip', '')),
        int(request.get('remote_port', 0) or 0),
        str(request.get('method', '')),
        str(request.get('host', '')),
        str(request.get('uri', '')),
        int(rec.get('status', 0) or 0),
        float(duration_ms),
        int(rec.get('size', rec.get('bytes_sent', 0)) or 0),
        str(extract_first(headers, 'User-Agent')),
        str(extract_first(headers, 'Cf-Ipcountry')),  # Country code from Cloudflare
        str(rec.get('err_id', '')),
        str(rec.get('err_trace', ''))
    )
    return row


async def flusher(queue):
    client = None
    while not stop_event.is_set():
        try:
            client = create_ch_client()
            break
        except Exception as e:
            logger.warning("ClickHouse client not ready in flusher (%s), retrying in 5s...", type(e).__name__)
            await asyncio.sleep(5)
    if client is None:
        return
    batch, batch_start = [], time.time()
    while not stop_event.is_set():
        try:
            item = await asyncio.wait_for(queue.get(), timeout=0.5)
            batch.append(item)
        except asyncio.TimeoutError:
            pass
        now = time.time()
        if not batch:
            batch_start = now
            continue
        if len(batch) >= BATCH_SIZE or now - batch_start >= FLUSH_INTERVAL:
            try:
                logger.info("Flushing %d rows to ClickHouse", len(batch))
                client.insert(CH_TABLE, batch, column_names=COLUMNS)
            except Exception as e:
                logger.error("Insert failed (%s)", type(e).__name__)
            batch.clear()
            batch_start = time.time()
    if batch:
        try:
            logger.info("Final flush of %d rows", len(batch))
            client.insert(CH_TABLE, batch, column_names=COLUMNS)
        except Exception as e:
            logger.error("Final insert failed (%s)", type(e).__name__)


async def reader(queue):
    last_ts = 0.0
    while not stop_event.is_set():
        try:
            last_ts = get_last_timestamp()
            break
        except Exception as e:
            logger.warning("ClickHouse not ready for last_ts (%s), retrying in 5s...", type(e).__name__)
            await asyncio.sleep(5)
    if stop_event.is_set():
        return
    logger.info("Starting reader loop")
    while not stop_event.is_set() and not os.path.exists(LOG_FILE):
        logger.warning("Log file %s not found yet, waiting 2s...", LOG_FILE)
        await asyncio.sleep(2)
    if stop_event.is_set():
        return
    start_offset = find_start_offset(LOG_FILE, last_ts)
    f = open(LOG_FILE, 'r', encoding='utf-8', errors='ignore')
    inode = os.fstat(f.fileno()).st_ino
    f.seek(start_offset)
    while not stop_event.is_set():
        line = f.readline()
        if not line:
            try:
                st = os.stat(LOG_FILE)
            except OSError as e:
                if e.errno == errno.ENOENT:
                    await asyncio.sleep(0.5)
                    continue
                else:
                    raise
            if st.st_ino != inode:
                logger.info("Detected log rotation, recalculating start offset")
                f.close()
                start_offset = find_start_offset(LOG_FILE, last_ts)
                f = open(LOG_FILE, 'r', encoding='utf-8', errors='ignore')
                inode = os.fstat(f.fileno()).st_ino
                f.seek(start_offset)
                continue
            await asyncio.sleep(0.2)
            continue
        try:
            rec = json.loads(line)
        except Exception as e:
            logger.warning("Failed to parse JSON line: %s", e)
            continue
        if rec.get('logger') != 'http.log.access':
            continue
        try:
            row = transform(rec)
        except Exception as e:
            logger.error("Transform error (%s)", type(e).__name__)
            continue
        await queue.put(row)
        logger.debug("Row queued, timestamp=%s", row[0])


def handle_signal(signum, frame):
    logger.info("Received signal %d, shutting down", signum)
    stop_event.set()


async def _run():
    queue = asyncio.Queue(maxsize=50000)
    await asyncio.gather(reader(queue), flusher(queue))


def main():
    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)
    while not stop_event.is_set():
        try:
            ensure_schema()
            break
        except Exception as e:
            logger.warning("ClickHouse not ready (%s), retrying in 5s...", type(e).__name__)
            stop_event.wait(5)
    if stop_event.is_set():
        return
    logger.info("Schema ready, starting log sync")
    asyncio.run(_run())


if __name__ == '__main__':
    main()
