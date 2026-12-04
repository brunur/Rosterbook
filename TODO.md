# TODO

- Stop/kill the debug `rosterbook --minimized` process when done working on this project for the day. It was found running in the background pinning 63% CPU continuously (189 CPU-minutes over ~5 hours), driving CPU temps into the high 70s°C and keeping case fans maxed out. Debug builds are unoptimized and shouldn't be left running unattended.
