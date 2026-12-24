#!/usr/bin/env python3
"""
Yasaboy HomeCloud — Lightweight Production Health and Transfer Monitor
Monitors core services, storage thresholds, network carrier, and system pressure.
"""

import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

TRANSFER_ROOT = Path("${HOMECLOUD_TRANSFER_DIR:-/var/lib/homecloud/transfers}")
INCOMPLETE_DIR = TRANSFER_ROOT / ".incomplete"
SERVICES = [
    "voxl-physical.service",
    "homecloud-transfer.service",
    "nginx.service",
    "cloudflared.service",
    "smbd.service",
    "ssh.socket",
]

def check_services():
    status = {}
    for svc in SERVICES:
        try:
            res = subprocess.run(["systemctl", "is-active", svc], capture_output=True, text=True)
            status[svc] = res.stdout.strip() == "active"
        except Exception as e:
            status[svc] = False
    return status

def check_storage():
    stat = shutil.disk_usage(TRANSFER_ROOT if TRANSFER_ROOT.exists() else "/")
    incomplete_bytes = 0
    incomplete_count = 0
    if INCOMPLETE_DIR.exists():
        for p in INCOMPLETE_DIR.glob("*"):
            if p.is_file():
                try:
                    incomplete_bytes += p.stat().st_size
                    incomplete_count += 1
                except OSError:
                    pass

    avail_gb = stat.free / (1024**3)
    total_gb = stat.total / (1024**3)
    used_pct = round(((stat.total - stat.free) / stat.total) * 100, 1)
    
    return {
        "total_gb": round(total_gb, 2),
        "available_gb": round(avail_gb, 2),
        "used_pct": used_pct,
        "low_storage_warning": avail_gb < 10.0,
        "incomplete_uploads_count": incomplete_count,
        "incomplete_uploads_bytes": incomplete_bytes,
    }

def check_network():
    carrier_up = False
    link_speed = "Unknown"
    ip_addr = "Unknown"
    
    try:
        ip_res = subprocess.run(["ip", "-br", "addr", "show", "enp0s31f6"], capture_output=True, text=True)
        for line in ip_res.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[1].upper() == "UP":
                carrier_up = True
                ip_addr = parts[2].split("/")[0]
    except Exception:
        pass

    speed_file = Path("/sys/class/net/enp0s31f6/speed")
    if speed_file.exists():
        try:
            link_speed = f"{speed_file.read_text().strip()} Mbps"
        except OSError:
            pass

    return {
        "interface": "enp0s31f6",
        "carrier_up": carrier_up,
        "ip_address": ip_addr,
        "link_speed": link_speed,
    }

def check_system_pressure():
    load1, load5, load15 = os.getloadavg()
    mem_avail_gb = 0
    swap_used_mb = 0
    try:
        with open("/proc/meminfo") as f:
            meminfo = {}
            for line in f:
                parts = line.split(":")
                if len(parts) == 2:
                    meminfo[parts[0].strip()] = int(parts[1].split()[0])
            mem_avail_gb = round(meminfo.get("MemAvailable", 0) / (1024**2), 2)
            swap_total = meminfo.get("SwapTotal", 0)
            swap_free = meminfo.get("SwapFree", 0)
            swap_used_mb = round((swap_total - swap_free) / 1024, 1)
    except Exception:
        pass

    return {
        "load_avg_1m": round(load1, 2),
        "load_avg_5m": round(load5, 2),
        "available_ram_gb": mem_avail_gb,
        "swap_used_mb": swap_used_mb,
    }

def generate_report(as_json=False):
    services = check_services()
    storage = check_storage()
    network = check_network()
    pressure = check_system_pressure()

    all_healthy = (
        all(services.values())
        and network["carrier_up"]
        and not storage["low_storage_warning"]
        and pressure["load_avg_1m"] < 12.0
    )

    report = {
        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S %Z"),
        "healthy": all_healthy,
        "services": services,
        "storage": storage,
        "network": network,
        "system": pressure,
    }

    if as_json:
        print(json.dumps(report, indent=2))
        return

    print("===========================================================")
    print("      YASABOY HOMECLOUD — PRODUCTION HEALTH MONITOR")
    print(f"      Status: {'HEALTHY' if all_healthy else 'ATTENTION REQUIRED'} | {report['timestamp']}")
    print("===========================================================")
    print("Core Services:")
    for svc, active in services.items():
        print(f"  [{'✔' if active else '✖'}] {svc:<28} : {'ACTIVE' if active else 'INACTIVE/FAILED'}")
    
    print("\nStorage Subsystem:")
    print(f"  Available Space : {storage['available_gb']} GB of {storage['total_gb']} GB ({100 - storage['used_pct']}%)")
    print(f"  Disk Utilization: {storage['used_pct']}% {'[WARNING: LOW STORAGE]' if storage['low_storage_warning'] else '[NORMAL]'}")
    print(f"  Incomplete Files: {storage['incomplete_uploads_count']} files ({round(storage['incomplete_uploads_bytes'] / (1024**2), 2)} MB)")

    print("\nNetwork & Interfaces:")
    print(f"  Interface       : {network['interface']} ({'LINK UP' if network['carrier_up'] else 'LINK DOWN'})")
    print(f"  LAN Address     : {network['ip_address']} @ {network['link_speed']}")

    print("\nSystem Pressure:")
    print(f"  CPU Load (1m)   : {pressure['load_avg_1m']} (5m: {pressure['load_avg_5m']})")
    print(f"  Available RAM   : {pressure['available_ram_gb']} GB")
    print(f"  Swap Used       : {pressure['swap_used_mb']} MB")
    print("===========================================================")

if __name__ == "__main__":
    as_json = "--json" in sys.argv
    generate_report(as_json=as_json)
