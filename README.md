# NovaMac

A small native Mac app for Novastar sending processors (MCTRL4K, VX1000). It was written from scratch, based on what we learned from NovaLCT 5.9.3 with REA (see the project notes for evidence).

Version 0.4 does this:
- **Show files:** one file holds every processor in your rig (for example the MCTRL4K and the VX1000), how to reach each one, its screen mapping and its brightness
- **Several processors at once:** each has its own link (network, USB serial or demo) and connects separately; the mapping page shows all walls side by side
- Finds processors on the network and connects over TCP 5200 or the USB serial cable (115200 8N1)
- Identifies each processor (model, name, serial number, outputs, max packet size) and warns when the box that answers isn't the one the show expects
- Brightness, port by port, the way NovaLCT does it
- **Screen mapping:** cabinets on a grid, wired to each output in cable order; read it back from the processor or send it
- **Save to processor:** keeps the mapping and brightness after a power cycle
- **Test page:** the receiving cards' own test patterns, black, freeze, one output at a time, and walking a cable cabinet by cabinet
- **Health page:** live monitoring during a show. How many cabinets each output sees, link per output, input signal and refresh, card temperature and voltage, with alarms when a cabinet or cable drops out
- Reads any register (read only), with a live packet log

It does **not** run calibration, set up receiving cards (scan type, module data), or update firmware. Keep using NovaLCT in a Windows VM for those.

## Build

- You need Xcode or the Command Line Tools (Swift 5.9+). Install them with `xcode-select --install` if you don't have them.
- In Terminal, from this folder, run:

```
./build-app.sh
open build/NovaMac.app
```

- The first time it searches the network, macOS asks for Local Network permission. Allow it.

## Try it without hardware

- **Inside the app:** pick **Demo** in the sidebar and press Connect. That gives you a pretend MCTRL4K or VX1000.
- **Over the real network and serial code:** run the simulator in a Terminal window:

```
build/novasim --model vx1000 --name "STAGE LEFT" --pty
```

- Then in the app:
  - **Network:** press Find on network, or type `127.0.0.1`, then Connect.
  - **USB serial:** paste the `/dev/ttys…` path novasim prints into the Path field, then Connect.
- The simulator prints every packet it receives, and the brightness on each port after every change.

## Show files and several processors

- The sidebar lists the processors in the show. **Add** puts in another MCTRL4K or VX1000; click one to select it.
- Each processor has its own link settings below the list. **Connect all** connects every one; tick **Connect all when NovaMac opens** if you always use the same rig.
- The first time a processor connects, NovaMac remembers its serial number. If a different box answers later, it shows a warning and won't send to it until you press **Remember this processor**.
- Cascaded processors on one cable: give each entry the same IP (or serial port) and a different **Sender on this link** number. They share one connection.
- **Show menu** (top right) or File menu: New, Open, Save, Save As. The show is also kept between launches. A layout file from NovaMac 0.2 opens as a one-processor show, or use **Import a layout** to load it into the selected processor.

## Screen mapping

- Open the **Screen mapping** page (top of the window). It works offline, so you can plan layouts before the show.
- With **All walls** on, every processor's wall is drawn, placed by its **On stage** position (only for the picture). Click another wall to switch to that processor.
- **Wall:** cabinet size in pixels, columns and rows, and where the wall's top-left pixel sits in the processor's input.
- **Wiring by hand:** pick an output on the right, then click cabinets in the order the cable runs, or drag across them. The dot marks where the cable from the processor plugs in. Click the last cabinet again to take it off, Option-click to remove any cabinet, ⌘Z to undo.
- **Wiring automatically:** pick the start corner, columns or rows, snake or not, and cabinets per output, then **Wire whole wall**. Or fill a rectangle for one output.
- The load bar on each output compares its pixels with the usual 655,360 per gigabit port. Going over is flagged, not blocked.
- **Read** pulls the processor's current mapping (and brightness) back into the grid. **Send…** writes it after a confirmation, as **Send** (live only) or **Send and save**.
- **Whole show:** **Send all…** sends every connected processor its mapping and brightness, with or without saving. **Read all** reads them all back.

## Save to processor

- **Save…** (mapping page) or **Save to processor…** (Processor page) keeps what's running now after a power cycle: the sender's settings including the mapping, and the receiving cards' settings including brightness.
- Outputs showing a test pattern are put back to video first, so a pattern never gets saved.
- It takes a few seconds: about 3 for the sender, then a wait while the cards write their flash. NovaMac then checks that a card answers again.
- NovaLCT also stores its own description of the screen in the processor. NovaMac doesn't update that, so NovaLCT's "read from hardware" may still show the old layout even though the wall runs the new one.

## Test page

- **Everything back to video** returns every output to normal.
- **Patterns:** red, green, blue, white, lines, gray ramp and aging come from the receiving cards, so they show the cabling even with no video. Also **Black** and **Freeze**. Apply to the wired outputs, all outputs, or ones you pick.
- **Check one output:** shows one output and blacks out the rest. Step through with the arrows.
- **Walk a cable:** one output goes red and one cabinet on it white, in cable order. Step through and compare the white cabinet with the one highlighted on the map.
- All of it is live only and clears on a power cycle.
- Limits for now: one rectangular grid of same-size cabinets per sender, no redundancy, no zoom, no virtual pixels, no free routing.

The same from Terminal:

```
build/novactl map new wall.json --cabinet 192x108 --grid 10x5 --per-port 5 --start bottom-left
build/novactl map show wall.json --model vx1000        # print the grid and every register write
build/novactl map send wall.json --host 192.168.0.10 --yes
build/novactl map read --host 192.168.0.10 --cabinet 192x108 --out back.json

build/novactl show new rig.json --proc "Left=host:192.168.0.10@left.json#mctrl4k" --proc "Right=host:192.168.0.11@right.json#vx1000"
build/novactl show send rig.json --save --yes           # mapping + brightness to every processor, then save
build/novactl show read rig.json --out back.json

build/novactl save --host 192.168.0.10 --cabinet 192x108 --yes
build/novactl pattern red --host 192.168.0.10 --ports 0-3     # also: normal black freeze green blue white hlines vlines diagonal gray aging
```

To try saving without hardware, run two simulators and power-cycle one with `kill -USR1 <pid>` (novasim prints its pid): only saved settings come back.

## Health page

- Press **Start monitoring**. Every connected processor gets checked every 2 seconds (1 to 30, your choice). Each check reads:
  - The link on each output (the same status bits NovaLCT's monitor reads).
  - Input signal and refresh rate.
  - Every cabinet the processor is set up for: does its card answer, and its temperature and voltage if the card reports them.
- **The map** shows every wall. Cabinets that stop answering go red with a cross, hot ones orange, low voltage yellow. A processor that stops answering turns gray.
- **The tiles** on the right show each output as answering/expected and its hottest card. Hover an output for every cabinet on it.
- **Alarms:** a red banner on every page, the Dock badge, a sound that repeats every 10 s until you press Silence, and a macOS notification.
- A cabinet, cable or signal has to fail 2 checks in a row before it alarms, so one dropped packet doesn't set it off. You can change that, the temperature limit (70 °C) and the voltage limit (4.4 V). Those two limits are my starting points, not Novastar's; check your cabinet maker's specs.
- When the cabinets after a certain point on a cable all stop answering, the alarm says where to look: "check the cable after cabinet 3 (column 1, row 3)".
- Checks pause while you send, save or test, and for 3 seconds after.
- If a processor drops off the network and comes back, monitoring reconnects by itself.
- If the show file and the processor disagree on how many cabinets an output has, the tile says so. Send the mapping, or read it back, so the map marks the right cabinets.
- Health checks stay out of the packet log so it doesn't fill up.
- **Start monitoring when NovaMac opens**, together with **Connect all when NovaMac opens**, makes the Mac a monitor station that comes back on its own after a restart.

From Terminal:

```
build/novactl health --host 192.168.0.10                       # one check, printed
build/novactl health --host 192.168.0.10 --watch 2 --layout left.json   # keep checking, print alarms
```

To try it without hardware, run novasim and step through faults with `kill -USR2 <pid>`: a cable break after cabinet 3 on output 1, no link on output 2, one card at 85 °C, no input signal, then back to normal.

## Command line

```
build/novactl discover
build/novactl identify --host 192.168.0.10          # or --serial /dev/cu.SLAB_USBtoUART
build/novactl get-brightness --host 192.168.0.10 --port 0
build/novactl set-brightness 40% --host 192.168.0.10  # all ports of a known model, or --ports 0-15
build/novactl read 0x00000002 2 --host 192.168.0.10 -v
```

- Add `-v` to any command to print every packet.

## First time on real hardware

Do it at a moment when a wrong brightness doesn't matter.
1. `novactl identify` first. Check that the model ID and serial number look right.
2. `novactl get-brightness --port 0` to read the current level.
3. Set one port only, e.g. `novactl set-brightness 50% --ports 0`, and look at the wall.
4. Then try all ports, and then the app.
5. If anything looks wrong, power-cycle the processor. Nothing here writes to flash.

For screen mapping and saving on real hardware:
1. In NovaLCT, save the current config to a file first, so you can always put it back.
2. Read first (Read all, or `novactl show read`) and compare it with what you see on the wall. Reading changes nothing.
3. Use the Test page: solo each output and walk a cable to check the map against the real cabling.
4. Send (live only) a layout that matches the wall. Check it on a test pattern and with video.
5. If it looks wrong, power-cycle the processor. That restores the saved mapping.
6. Only once it's right, Save to processor. After that a power cycle keeps the new mapping, so step 1 is your way back.

## Things not checked against real hardware yet
- How processors answer discovery: some may reply to port 3800 instead of the sender's port. NovaMac listens on 3800 when it's free.
- Brightness read: NovaMac reads from card 0 on the first port in your list.
- Name length: NovaLCT effectively uses only byte 17 of the name block, and NovaMac copies that.
- Screen mapping: the write sequence and addresses come from NovaLCT (REA-confirmed), but the order and timing have only run against the simulator. NovaMac addresses most mapping writes to the one sender you're connected to, where NovaLCT sends some to every sender (0xFF). The recalculate command still goes to every sender, like NovaLCT.
- Saving: the registers are REA-confirmed and the order follows NovaLCT, but it has only run against the simulator. NovaMac saves one sender at a time; NovaLCT sends the save to every sender (0xFF) and also saves redundancy, distributor boxes and a 3D flag, which NovaMac skips.
- Test patterns on a single cabinet (Walk a cable) use the card index; NovaLCT does address single cards this way elsewhere, but its test screen only uses whole outputs.
- Reading cabinet size back from the first receiving card is a guess at how the cards answer a 2-byte read. If it fails, the app uses the size you typed.
- Health monitoring: the addresses (link status block, input signal, refresh, the 82-byte card monitoring block) and the value decoding come from NovaLCT (REA-confirmed addresses, decoding read from the code), but they have only run against the simulator. Two things to watch on the real wall:
  - Whether a missing card makes the sender answer "timeout" (ack 1) or not answer at all. NovaMac treats both as missing.
  - Whether your receiving cards report temperature and voltage without a separate monitoring card. If they don't, the tiles say so and you still get the cabinet count.
- The output link bits cover 16 outputs. Both of your processors have 16 or fewer.
- The MCTRL4K's USB port is probably a Silicon Labs CP210x chip. Newer macOS versions usually have a driver built in; if no `cu.SLAB…` or `cu.usbserial…` port appears, install the Silicon Labs VCP driver.

## Layout

- `Sources/NovaKit`: protocol, transports, discovery, client, mapping, saving, test patterns, health monitoring, show files and the simulated device. Foundation only.
- `Sources/NovaMac`: the SwiftUI app.
- `Sources/novactl`, `Sources/novasim`: command-line tools.
- `Tests/NovaKitTests`: 44 tests (Swift Testing), including a byte-for-byte match of a packet taken from NovaLCT. `swift test` needs full Xcode: the Command Line Tools alone ship no test framework. Without Xcode, `novasim` + `novactl` exercise the same code.
