#!/usr/bin/env python3
"""Read a complete 1MiB public MP4 prefix with curl and repeat at one candidate IP.

Run on the intended network. --vantage-label is descriptive, not location proof.
Pinning an IP does not establish that the provider used the same cache instance.
"""

import argparse
from datetime import datetime, timezone
import hashlib
import ipaddress
import json
from pathlib import Path
import re
import subprocess
import tempfile
import time
from urllib.parse import urlsplit

PREFIX_BYTES = 1048576


def validate(curl_code, metrics, headers, size, digest, args):
    return {
        "curlCompleted": curl_code == 0,
        "http206": metrics.get("http_code") == 206,
        "http2": metrics.get("http_version") in ("2", "2.0"),
        "candidateIPMatched": metrics.get("remote_ip") == args.node_ip,
        "contentRangeMatched": headers.get("content-range")
        == f"bytes 0-{PREFIX_BYTES - 1}/{args.total_bytes}",
        "etagMatched": headers.get("etag") == args.etag,
        "completeBodyBytes": size == PREFIX_BYTES,
        "curlDownloadedBytes": metrics.get("size_download") == PREFIX_BYTES,
        "prefixSHA256Matched": digest == args.sha256,
    }


def response_headers(raw):
    blocks = [b for b in raw.replace("\r\n", "\n").split("\n\n") if b.startswith("HTTP/")]
    if not blocks:
        return {}
    allowed = {
        "age", "cache-control", "content-range", "content-length", "content-type",
        "etag", "x-qnm-cache", "x-reqid", "x-m-reqid", "x-m-log", "x-qiniu-zone",
    }
    result = {}
    for line in blocks[-1].splitlines()[1:]:
        key, sep, value = line.partition(":")
        if sep and key.lower() in allowed:
            result[key.lower()] = value.strip()[:512]
    return result


def measure(args, lap):
    host = urlsplit(args.url).hostname
    started = datetime.now(timezone.utc).isoformat(timespec="milliseconds")
    with tempfile.TemporaryDirectory(prefix="brighton-complete-range-") as tmp:
        body, header_file = Path(tmp, "body"), Path(tmp, "headers")
        command = [
            "curl", "--silent", "--show-error", "--http2", "--ipv4", "--noproxy", "*",
            "--resolve", f"{host}:443:{args.node_ip}",
            "--range", f"0-{PREFIX_BYTES - 1}",
            "--header", f"If-Match: {args.etag}", "--header", "Accept-Encoding: identity",
            "--connect-timeout", "8", "--max-time", "40",
            "--max-filesize", str(PREFIX_BYTES), "--dump-header", str(header_file),
            "--output", str(body), "--write-out", "%{json}", args.url,
        ]
        result = subprocess.run(command, capture_output=True, text=True, timeout=45)
        metrics = json.loads(result.stdout) if result.stdout else {}
        headers = response_headers(header_file.read_text() if header_file.exists() else "")
        data = body.read_bytes() if body.exists() else b""
        digest = hashlib.sha256(data).hexdigest()
        checks = validate(result.returncode, metrics, headers, len(data), digest, args)
        timings = {
            key: round(float(metrics[key]) * 1000, 3)
            for key in ("time_namelookup", "time_connect", "time_appconnect", "time_starttransfer", "time_total")
            if isinstance(metrics.get(key), (int, float))
        }
        if "time_starttransfer" in timings and "time_appconnect" in timings:
            timings["afterConnectFirstByteMs"] = round(timings["time_starttransfer"] - timings["time_appconnect"], 3)
        return {
            "round": lap, "startedUTC": started,
            "completedUTC": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
            "curlExitCode": result.returncode, "curlError": result.stderr.strip()[:512],
            "checks": checks, "validCompleteRange": all(checks.values()),
            "receivedBytes": len(data), "receivedSHA256": digest,
            "httpVersion": metrics.get("http_version"), "remoteIP": metrics.get("remote_ip"),
            "timingsMs": timings, "responseHeaders": headers,
        }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--node-ip", required=True)
    parser.add_argument("--total-bytes", type=int, required=True)
    parser.add_argument("--etag", required=True)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--vantage-label", default="unverified")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    url = urlsplit(args.url)
    if (url.scheme != "https" or url.hostname != "resource.housebell.co" or
            url.query or url.fragment or url.username or url.password or
            url.port not in (None, 443) or not url.path.endswith(".mp4")):
        parser.error("Expected a public Housebell HTTPS MP4 URL without query or credentials")
    try:
        ipaddress.IPv4Address(args.node_ip)
    except ValueError:
        parser.error("Expected an IPv4 candidate node address")
    if not 1 <= args.rounds <= 5 or args.total_bytes < PREFIX_BYTES:
        parser.error("Expected 1–5 rounds and a file at least 1MiB")
    if not re.fullmatch(r"[0-9a-f]{64}", args.sha256) or "\n" in args.etag or "\r" in args.etag:
        parser.error("Invalid SHA256 or ETag")
    args.out.parent.mkdir(parents=True, exist_ok=True)
    report = {
        "schema": 1, "url": args.url, "candidateNodeIP": args.node_ip,
        "range": f"bytes=0-{PREFIX_BYTES - 1}", "expectedPrefixSHA256": args.sha256,
        "vantageLabel": args.vantage_label, "networkLocationVerified": False,
        "cacheInstanceVerified": False, "scope": "Complete body and repeat-read check; IP pinning alone does not establish a cache instance or test-origin geography.",
        "rows": [],
    }
    with args.out.open("x") as output:
        for lap in range(1, args.rounds + 1):
            row = measure(args, lap)
            report["rows"].append(row)
            output.seek(0)
            json.dump(report, output, ensure_ascii=False, indent=2)
            output.write("\n")
            output.truncate()
            output.flush()
            print(json.dumps({"round": lap, "valid": row["validCompleteRange"], "bytes": row["receivedBytes"], "headers": row["responseHeaders"], "timings": row["timingsMs"]}, ensure_ascii=False), flush=True)
            if lap < args.rounds:
                time.sleep(2)
    return 0 if all(row["validCompleteRange"] for row in report["rows"]) else 1


if __name__ == "__main__":
    raise SystemExit(main())
