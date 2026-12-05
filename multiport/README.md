# Multiport (Lua addon for Ashita v4)

Syncs homepoint teleports across multibox clients. A Lua rewrite of the
[Multiport plugin by Ushikai](https://github.com/justinchervony/multiport),
whose DLL ships only as a Debug build and won't load on normal PCs.

## Install
1. Copy `multiport.lua` and `hptable.lua` from this folder into `Ashita/addons/multiport/`.
2. Load the Multisend plugin, then `/addon load multiport` on **every** client.
   All clients must run the same version (1.4-lua).

## Usage
Each character stands within 6 yalms of any homepoint crystal. The main uses
its crystal normally; the alts follow to the same homepoint from their own
nearest crystal. An alt that can't follow sends the main a single /tell and stops.

Commands: `/multiport start|stop|cancel|debug` (`/mp` for short).

## Warning
This addon injects game packets on the alt side. Many private servers forbid
that. Check your server's rules (and get staff approval) before using it.
