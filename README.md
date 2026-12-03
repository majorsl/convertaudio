# convertaudio
A script that will keep only eng/und audio tracks from MKV files (und are often default eng tracks from poor encodes). Call the script with a trailing file path and it will process the items in that location.

This script is useful to call with a tool like Tdarr for use in a flow. Your Tdarr OS will still require the below dependencies installed. If Tdarr ever includes all of the below items available to flows, I'd probably do a proper plug-in for it.

*Process*
When processing files, the changes are written to a temp file. Upon success, the original file is removed and replaced with the updated version.

*Requirements*

1. ffmpeg
2. jq

*AI Disclosure*

Much of the script is written by me, however, some of the more complex items such as detection, and parsing I needed some help with how to accomplish. AI was used to help write some of these functions with me doing code review and testing. AI did not have direct access to modify this script, I used browser chat with needed copy/pasted sections for assistance. AI also assisted with the version change summaries.
