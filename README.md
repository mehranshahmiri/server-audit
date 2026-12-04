# 🖥️ server-auditor

A single-file Bash script that benchmarks Linux servers across CPU, memory, disk I/O, and network — then scores them against a hardware-tier profile and runs an AI analysis via the Gemini API.

```
╔═══════════════════════════════════════╗
║    SERVER AUDITOR v10.0                ║
╚═══════════════════════════════════════╝
```

---

## Features

- **Automatic hardware profiling** — detects MICRO / STANDARD / PERFORMANCE / ENTERPRISE tier and scales scoring targets accordingly
- **Four benchmarks** — CPU (sysbench prime), memory bandwidth, disk 4K random IOPS (fio), and network speed (Cloudflare edge via curl)
- **Weighted scoring** — CPU 35% · Disk 30% · Network 25% · Memory 10%, each normalized 0–10 against the detected profile
- **Visual report** — color-coded bar graphs, star rating, and per-component breakdown printed to terminal
- **Gemini AI analysis** — sends results to Gemini 2.5 Flash for a concise verdict, bottleneck identification, workload fit, and one optimization recommendation
- **JSON report** — saves a structured audit file to `/tmp/server-audit-<timestamp>.json` (chmod 600)
- **Auto dependency management** — installs only the missing tools (sysbench, fio, jq, bc, curl) via apt/dnf/yum and offers to remove exactly what it added
- **NVMe-aware disk detection** — reports NVMe, SSD or HDD for the disk that holds the test directory
- **Nearest-edge network test** — four parallel streams to Cloudflare for download and upload
- **Safe cleanup** — temp files removed on exit via trap; removal never runs `autoremove` and never touches tools that were already installed

---

## Requirements

- Linux (Ubuntu/Debian, RHEL/Fedora, or compatible)
- Root access (`sudo`)
- `curl`, `bash` (pre-installed on most distros)
- Internet access for the network test and optional Gemini API
- 2 GB free on the disk being tested

---

## Usage

### Basic run (no AI analysis)

```bash
sudo bash server-audit.sh
```

### Test a different disk

```bash
sudo AUDIT_DIR=/mnt/data bash server-audit.sh
```

### With Gemini AI analysis

```bash
export GEMINI_API_KEY="your_key_here"
sudo -E bash server-audit.sh
```

> `-E` is required so `sudo` inherits your environment variables.

### Getting a Gemini API key

1. Go to [Google AI Studio](https://aistudio.google.com/app/apikey)
2. Create a free API key
3. Export it before running (see above)

---

## Sample Output

```
═══════════════════════════════════════════════════════
         SERVER PERFORMANCE REPORT v10.0
═══════════════════════════════════════════════════════
  System : Ubuntu 24.04.1 LTS
  CPU    : Intel Xeon E5-2680 v4 × 8
  RAM    : 16.00 GB  |  Disk: SSD
  Profile: PERFORMANCE
  Uptime : up 12 days, 4 hours
-------------------------------------------------------
  Network ↓ 842 Mbps  ↑ 610 Mbps  ping 4ms
  CPU       1243 eps  (8-thread, prime to 20000)
  Memory    14208 MiB/s
  Disk      18721 IOPS  (4K random R+W)
-------------------------------------------------------
  Network  [████████░░] 8.42/10
  CPU      [████████░░] 8.29/10
  Memory   [█████████░] 9.47/10
  Disk     [██████████] 10.00/10
-------------------------------------------------------
  OVERALL  [████████░░] 8.9/10 ★★★★☆
═══════════════════════════════════════════════════════
```

---

## Scoring

| Tier        | RAM       | Cores | Net target | CPU target | IOPS target | Mem target |
|-------------|-----------|-------|------------|------------|-------------|------------|
| MICRO       | ≤ 2 GB    | ≤ 2   | 200 Mbps   | 300 eps    | 1,000       | 4,000 MiB/s|
| STANDARD    | ≤ 8 GB    | ≤ 4   | 500 Mbps   | 800 eps    | 5,000       | 8,000 MiB/s|
| PERFORMANCE | ≤ 16 GB   | ≤ 8   | 1,000 Mbps | 1,500 eps  | 15,000      | 15,000 MiB/s|
| ENTERPRISE  | > 16 GB   | > 8   | 2,000 Mbps | 3,000 eps  | 40,000      | 25,000 MiB/s|

Each subscore = `(measured / target) × 10`, clamped at 10.  
Final score = weighted average of all four subscores.

---

## JSON Report

After each run, a report is saved to `/tmp/server-audit-<timestamp>.json`:

```json
{
  "timestamp": "2025-04-23T10:00:00Z",
  "system": {
    "os": "Ubuntu 24.04.1 LTS",
    "kernel": "6.8.0-45-generic",
    "cpu_model": "Intel Xeon E5-2680 v4",
    "cpu_cores": 8,
    "ram_gb": 16.00,
    "disk_type": "SSD",
    "ip": "1.2.3.4",
    "org": "AS12345 Example Datacenter"
  },
  "metrics": {
    "download_mbps": 842,
    "upload_mbps": 610,
    "ping_ms": 4,
    "cpu_eps": 1243,
    "memory_mibps": 14208,
    "disk_iops": 18721
  },
  "scores": {
    "network": 8.42,
    "cpu": 8.29,
    "memory": 9.47,
    "disk": 10.00,
    "overall": 8.9
  },
  "profile": "PERFORMANCE"
}
```

---

## Notes

- The script installs tools silently and asks to remove the ones it added at the end. Without a terminal, it removes them
- The network test transfers up to about 140 MB; the score is 0 if outbound HTTPS to speed.cloudflare.com is blocked
- Gemini analysis is optional and purely additive — the script is fully functional without an API key
- The disk benchmark writes 1 GB of temporary files to `/var/tmp` (or `AUDIT_DIR`) with direct I/O, then deletes them. RAM-backed filesystems are rejected

---

## License

MIT — do whatever you want with it.
