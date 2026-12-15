# PPoGATT version 1 versus version 0

Sources: PebbleOS main `subsys/pp/transports/gatt/ppogatt.c`, `ppogatt_internal.h`,
`docs/subsystems/pp/transports.md`; 4.47.3 notes and `diff-10ac.txt`.

## Who supports what

- Main speaks version 1 only: `PPOGATT_VERSION 0x01` (`ppogatt_internal.h:36`).
  It rejects a meta whose [min,max] excludes 1 (`ppogatt.c:898`).
- 4.47.x supports 0 and 1: `client->version = PPOGATT_MAX_VERSION` (`diff-10ac.txt:146`)
  and the V0/V1 test split (`diff-10ac.txt:411-444`). So `[1,1]` suits both.

## What changes on the wire

- **Meta** (`ppogatt_internal.h:123-128`): min, max, UUID x16, session type.
  The session byte is now mandatory: shorter than 19 bytes is rejected
  (`ppogatt.c:894`). V0 meta was 18 bytes. Type 0 system, 1 hybrid; at or above
  2 is rejected (`ppogatt.c:912`). Any non-system UUID is an app session
  whatever the type says (`ppogatt.c:917-924`).
- **Reset request** from the watch: `[version, 12-byte serial]`
  (`ppogatt_internal.h:103-110`, `ppogatt.c:1495-1502`). Header is
  `type | sn << 3`, sn 0.
- **Reset complete** carries `[max_rx_window, max_tx_window]`
  (`ppogatt_internal.h:112-115`, `ppogatt.c:1509-1515`). Without them the watch
  logs a warning and uses window 4 (`ppogatt.c:669-671`).
- **Windows**: the watch proposes tx 31 and rx about 18 and takes the smaller of
  each pair with the phone's (`ppogatt.c:566-567`, `678-681`). V0 had a fixed
  window of 4.
- **Acks** are coalesced: sent at half the rx window or after 200 ms
  (`ppogatt.c:745-748`). Acks stay cumulative; header unchanged. V0 acked
  every packet.
- **Handshake order** (`transports.md:156-171`): watch reads meta, subscribes,
  sends reset request; phone answers reset complete; the watch opens and sends
  its own reset complete. If the phone sends the reset request
  (`ppogatt.c:622-634`), the watch answers with reset complete and waits for ours.
- Unchanged: packet types, 5-bit sequence modulo 32, data layout.

## Our change

Announce `[1,1]`, send the windows `[4,4]` in every reset complete, cap our
send window by the watch's rx window, and keep the version byte in our reset
request. Peers sending a bare reset complete still work (window 4).
