#!/bin/sh
# Name: noface
# Author: noface
# Icon: data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAAAAACPAi4CAAAAbElEQVR42u3XMQ6AMBQCUI7G/S+li1qHVhv4iUmFnTcDNjNYEuBD3gBOZQhwOn2AVARI/ZsArd8EiP1LgNo/hSKAlIUAB0DqQoAAAQIECLAikH1QAXy/E/2p649tf+77h8O/PP7pKrh9//zOO0lrdsa8d+eoAAAAAElFTkSuQmCC
# PLACEHOLDER ICON: the line above is a gray square standing in for noface's icon.
#
# The one script noface keeps, as the Kindle's launchers run only a shell file. Its
# library lists this file, copied into documents/, as noface and runs it when tapped;
# KPM runs the same file as kmc/kpm/packages/noface/launch.sh (";kpm launch noface").
# noface keeps both copies current from the one in its own folder.
# noface-launch does the rest (src/launch.zig): it leaves this script's session at
# once, so whatever ran it has its screen back, and opens noface once that is drawn.
exec /mnt/us/noface/noface-launch
