# Smart hospital private 5G

A small private 5G network with three slices: patient care, hospital staff and guests. All devices share one radio. Speed limits on the staff and guest slices keep heart monitor data on time when other people download a lot.

Term project for Introduction to Broadband Cellular Network Communication Systems (4G/5G/6G), Ostim Technical University, December 2026.

![Network drawing](docs/network.png)

## The slices

| Slice | Device | Slice type | Addresses | Speed limit |
| --- | --- | --- | --- | --- |
| Patient care | Heart monitor | SST 2 (low delay) | 10.45.0.0/16 | None |
| Hospital staff | Staff tablet | SST 1, SD 1 (internet) | 10.47.0.0/16 | 10 Mbit/s |
| Guests | Visitor phone | SST 1, SD 2 (internet) | 10.46.0.0/16 | 5 Mbit/s, can be turned off for the demo |

## What is real and what is simulated

- **Real software:** the 5G core (Open5GS), the slices, the speed limits, the charts and the live screen.
- **Simulated:** the antenna and all devices (UERANSIM), the 20 Mbit/s radio limit (Linux `tc`) and the heart monitor data. There is no patient data and no real radio.

## Results

Heart monitor delay in ms, measured on 28 December 2026 in five rounds on one Mac. Each number is the average of 100 messages.

| Test | Round 1 | Round 2 | Round 3 | Round 4 | Round 5 | Median |
| --- | --- | --- | --- | --- | --- | --- |
| Quiet network | 3.0 | 2.5 | 2.5 | 2.3 | 2.5 | **2.5** |
| Visitor flood, limit off | 41.5 | 42.1 | 41.9 | 42.3 | 42.4 | **42.1** |
| Visitor flood, limit on | 3.6 | 149.9 | 6.2 | 2.9 | 2.4 | **3.6** |
| Visitors and staff busy, limits on | 8.0 | 6.5 | 9.3 | 6.2 | 6.7 | **6.7** |

No message was lost. The 149.9 ms result stays in the table. The staff tablet was slow at the same moment and visitor speed fell, so the whole computer may have paused, but this is not proven.

![Live screen while staff and visitors both download](docs/live-screen-everyone-busy.png)

The picture replays numbers recorded during a run. Test data flows only from the network to the devices, and there is one device in each slice.

## Run it

You need an Intel Mac with macOS 10.15 to 13, at least 8 GB of memory and 30 GB of free disk. No Docker.

Run these once, in this order:

```bash
bash setup-vm.sh            # VirtualBox and an Ubuntu 22.04 virtual machine
bash setup-core.sh          # 5G core, antenna and the first device
bash setup-three-slices.sh  # slices, charts, live screen and all tests
```

After that:

```bash
bash run-screen.sh   # opens the live screen at http://127.0.0.1:3334
bash run-demo.sh     # opens the Grafana charts and runs the four tests
bash measure.sh      # records the live screen and runs the four tests five times
```

## Files

| File | What it does |
| --- | --- |
| `install-5g.sh` | Installs Open5GS, MongoDB and UERANSIM, and connects the first device |
| `install-antenna-fix.sh` | Makes the simulated antenna wait 20 seconds, not 2, before it drops a silent device |
| `install-slices.sh` | Makes the three slices, the speed limits and the separation between slices |
| `install-charts.sh` | Radio limit, Prometheus, Grafana, the repair command and the tests |
| `install-screen.sh` | Installs the live screen as a service |
| `live-screen/server.js` | Measures the devices, starts downloads, sends numbers to the page |
| `live-screen/src/` | The React page |
| `live-screen/public/` | The built page |

The `setup-*`, `run-*` and `measure.sh` files run on the Mac. The `install-*` files run inside the virtual machine.

The SIM keys in `install-5g.sh` are the public test keys that come with UERANSIM. They do not belong to a real SIM card.

## Team

A group of five students. Team lead: Syed Rayyan Asif.

## Built with

[Open5GS](https://open5gs.org), [UERANSIM](https://github.com/aligungr/UERANSIM), [Prometheus](https://prometheus.io), [Grafana](https://grafana.com), [React](https://react.dev) and [Atkinson Hyperlegible](https://fontsource.org/fonts/atkinson-hyperlegible)
