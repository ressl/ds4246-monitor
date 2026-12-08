# DS4246 Monitor
<!-- ressl-badges -->
![Shell](https://img.shields.io/badge/Shell-89E051)
[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-support-ffdd00?logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/ressl)

A Bash script for monitoring NetApp DS4246 disk shelves (and compatible SES enclosures), disk SMART data, and system temperatures.

## Features

- **Automatic SES device discovery** via `lsscsi` — no manual configuration required
- **Multi-enclosure support** — monitors multiple DS4246 shelves simultaneously
- Enclosure temperatures, fan RPM, voltages, and power consumption
- Disk SMART health & temperatures (SAS/SATA)
- CPU and NVMe temperatures
- JSON output for Home Assistant / monitoring systems
- Watch mode with auto-refresh
- Cron mode with log rotation

## Requirements

```bash
apt install sg3-utils smartmontools lsscsi lm-sensors
```

## Usage

```bash
# Terminal output (SES devices are auto-discovered)
./ds4246-monitor.sh

# JSON output (e.g. for Home Assistant)
./ds4246-monitor.sh -j

# Watch mode (auto-refresh every 30s)
./ds4246-monitor.sh -w

# Watch mode with custom interval
./ds4246-monitor.sh -w -i 60

# Cron mode (logs to /var/log/ds4246-monitor/)
./ds4246-monitor.sh -c

# Manually specify a SES device (overrides auto-discovery)
./ds4246-monitor.sh -d /dev/sg0
```

## Cron Setup

```cron
*/5 * * * * /path/to/ds4246-monitor.sh -c 2>/dev/null
```

## Environment Variables

| Variable             | Default                    | Description                        |
|----------------------|----------------------------|------------------------------------|
| `SES_DEVICE`         | _(auto-discover)_          | Override SES device manually       |
| `REFRESH_INTERVAL`   | `30`                       | Watch mode refresh interval (s)    |
| `LOG_DIR`            | `/var/log/ds4246-monitor`  | Log directory for cron mode        |
| `LOG_RETENTION_DAYS` | `30`                       | Log retention in days              |
| `JSON_OUTPUT_FILE`   | `/tmp/ds4246-monitor.json` | JSON output file path              |

## JSON Output Structure

```json
{
  "timestamp": "2026-02-28T10:00:00Z",
  "enclosure_count": 2,
  "enclosures": [
    {
      "device": "/dev/sg0",
      "model": "NetApp DS4246",
      "slots_populated": 18,
      "slots_total": 24,
      "temperatures": [{"sensor": 0, "temperature": 32, "status": "ok"}],
      "fans": [{"fan": 0, "rpm": 3200, "status": "ok"}],
      "voltages": [{"rail": "5v", "voltage": 5.04}],
      "power_watts": 120
    }
  ],
  "disks": [
    {
      "device": "/dev/sda",
      "model": "ST4000NM0023",
      "serial": "Z1Z0XXXX",
      "health": "ok",
      "temperature": 36
    }
  ],
  "system": {
    "cpu": [{"label": "CPU", "temperature": 42}],
    "nvme": [{"device": "/dev/nvme0n1", "model": "Samsung 970 EVO", "temperature": 38}]
  }
}
```

## License

MIT

---

<!-- ressl-footer -->

[![Buy Me a Coffee](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-support-ffdd00?logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/ressl)

**Robert Ressl** · [ressl.ch](https://ressl.ch) · [@ressl](https://github.com/ressl)

If this project is useful to you, consider supporting development: [Buy Me a Coffee](https://buymeacoffee.com/ressl).

