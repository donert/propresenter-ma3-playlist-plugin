ProPresenter to GrandMA3 Playlist Plugin

This is a plugin for the GrandMA3 lighting console (v2.3.2). Its function is to pull the active playlist details from Renewed Vision's ProPresenter presentation platform and display it as a table within a window in a GrandMA3 View.  See https://help.malighting.com/grandMA3/2.3/HTML/plugins.html for information about writing Plugins. 

GrandMA3 shall use the ProPresenter streaming API to pull the details of the active playlist and keep updated as the ProPresenter state changes. See https://openapi.propresenter.com/#/ 

The default IP address for the Proprenter is 192.168.0.210, and a port of 1025. It would be good if the window could offer an option to change the IP and Port information which can be stored as part of the show data. 

The window should have a title which is the name of the active playlist. The main body of the window shall be a table filled with plain text. The table shall have four columns.

Column 1 - Active Indicator.
This column shall be blank except for the row which is the active presentation in which case it will have the value of ">". If it is possible the row could be highligthed instead. 

Column 2 - Presentation Name.
This column shall contain the names of the presentations in the playlist.

Column 3 - Current Slide Index
This shall be either a blank if the presentation is not active or if it is active the index of the current slide within the active presentation, starting at 1.

Column 4 - Total Slide Count
This shall be the total number of slides with the currrent rows presentation.

Additional requirements (added 2026-08-02 after initial acceptance testing):
1. Each column other than the active indicator shall have a column title.
2. The current and total slide numbers shall be centered in their columns.
3. If a ProPresenter header has a color, that color should be replicated as the
   background of the header's row in the plugin window (best effort, subject to
   MA3 UI support).
4. A new column "Groups" shall show, for the active presentation, the group of
   the current slide concatenated with the group of the next slide.
5. In addition to the ">" indicator, the active row shall be highlighted with a
   lighter grey background.

The deliverables are:
- working plugin code which can be deployed on a grandma3. The code should gracefully handle communication errors.
- a test strategy document, itemizing all of the test cases. If testing can be automated then the test automation approcach will be documented.
- A design.md document which describes the internal workings of the plugin.
- A README.md document suitable for github, which will also include the installation instructions.
- All artifacts are to be stored in a github repo (which doesn't yet exist).
