# A routing socket reports a vmnet network, not its guests' ARP entries

**Date:** 2026-12-04 · **Host:** M1 Max, 32 GB, macOS 27.2.1 (26B131) ·
**Binary:** a development build, sandboxed and signed with
`com.apple.vm.networking` and
`com.apple.developer.networking.topology-observation`, and the same probe
built as an unsandboxed command-line tool with no entitlements · **Guests:**
two Ubuntu Desktop 24.04.5 on one Shared Network

## Summary

The sandboxed app opens `socket(PF_ROUTE, SOCK_RAW, AF_INET)` and reads from
it. What arrives describes the bridge and other processes' route lookups; no
message is raised when an ARP entry is created, resolved, refreshed or
removed, so the socket cannot tell the app a guest's address.

- **The sandbox allows the socket.** It opened with an 8192-byte receive
  buffer and delivered the same eight messages as the unsandboxed tool running
  beside it.
- **No message for a guest's entry.** Each guest's entry was in the table at
  the first read after bootpd's `ACK sent` — 0.29 s after it (10:53:42.186 →
  10:53:42.471) and 0.47 s (10:54:24.302 → 10:54:24.767), reading every
  250 ms — and the socket delivered nothing for either.
- **No message for a refresh or a removal.** An entry's expiry moved by more
  than 3 s 66 times across all interfaces, six of them on the bridge, and an
  entry on `en0` left the table 2002 s past its expiry; none raised a message.
- **A network's start and stop are reported.** At start: `RTM_NEWADDR`,
  `RTM_ADD` for the subnet's cloning route (`192.168.65.0` on `bridge100`,
  sender pid 0) and `RTM_NEWMADDR`, 5.0 s before the first guest's ACK. At
  stop: two `RTM_DELETE` from InternetSharing's pid — the subnet route and an
  interface-scoped default route — and `RTM_DELMADDR`, 47 ms after
  InternetSharing logged `no internal interface left, stopping network`. The
  read 70 ms later held none of the network's four entries, and none of them
  got a message of its own. One was the entry of a guest force-stopped 444 s
  earlier, listed with its expiry still ahead until then.
- **Other processes' lookups are echoed, with MAC addresses.** Two `RTM_GET`
  replies to wifip2pd for the router on `en0` reached both sockets, each
  carrying the router's MAC address and expiry. The tool with no entitlement
  received them while its own table read returned no entries for the whole
  run.
- **The reported expiry wobbles by a second.** Successive reads of an entry
  nothing had touched returned `rmx_expire` 1_796_411_136, …137, …136.
- **Not observed.** No entry on the bridge reached its own expiry: the run
  lasted ten minutes and an entry lives twenty.
- **XNU's published source agrees.** At `xnu-12377.121.6`, the newest tag
  (the macOS 26 kernel), `rt_missmsg` has three callers — a failed lookup or
  an `RTF_XRESOLVE` clone (`bsd/net/route.c:1166`), a redirect (`:1661`) and
  IPv6 router discovery — and `rt_newaddrmsg` is called for an interface
  address and its subnet route. `bsd/netinet/in_arp.c` calls neither: a
  received ARP frame writes the MAC address and `rt_setexpire` (`:2089`–
  `:2095`), and the five-minute sweep deletes an expired entry with
  `rtrequest_locked(RTM_DELETE, …)` (`:706`), which sends nothing. The
  socket's protocol argument filters by the destination's address family
  (`bsd/net/raw_usrreq.c:109`), and `raw_input` drops a message that does not
  fit the receive buffer (`RAWRCVQ`, 8192 bytes) without setting an error on
  the socket (`:144`).

## Method

1. A probe (#2237) opened the socket at app launch and logged every message:
   type, interface, flags, sender pid, expiry, destination and gateway. Beside
   it, it read `{CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO}`
   every 250 ms and logged each entry added, removed, or changed in MAC
   address, flags, or expiry by more than 3 s.
2. The same source file, compiled with `swiftc` as a command-line tool with
   no entitlements, ran beside the app from before the first guest's start.
3. The app's, InternetSharing's and bootpd's records captured with
   `/usr/bin/log stream --level info --predicate 'subsystem BEGINSWITH "app.kernova" OR process == "InternetSharing" OR process == "bootpd"'`.
4. One guest started on a Shared Network with nothing else on it, then a
   second; the first force-stopped; the second force-stopped 444 s later,
   which stopped the network.
5. XNU's `bsd/net/route.c`, `bsd/net/rtsock.c`, `bsd/net/raw_usrreq.c` and
   `bsd/netinet/in_arp.c` (apple-oss-distributions/xnu) read for every caller
   of `rt_missmsg` and `rt_newaddrmsg` and every write of an ARP entry.
