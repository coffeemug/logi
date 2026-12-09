
A native MacOS app (written in Swift) to control logitech MX Master 3.

<img src="logiscroll.png" alt="The LogiScroll settings window" width="600">

I wanted to use MX Master 3 on my Mac, and bumped into two problems.
First, logitech software is bloatware. Second and more importantly,
I'm used to wonderful inertia scrolling from the iphone/trackpad, and
MX Master scrolling is a disaster on the Mac.

I checked out OpenLogi, Mos, Mac Mouse Fix, a few other apps, but
nothing quite worked well enough to have the scrollwheel disappear in
the background.

So I vibecoded LogiScroll. It's drives the mouse through the HID
protocol without LogiOptions+ bloatware, and I spent days tuning the
scrollwheel to feel like native inertia scrolling on the Mac.

To run: `swift run -c release LogiScroll` or just `swift run
LogiScroll`. 

There are tons of options, but they're all tuned pretty well IMO. The
only one you really want to play with is Scrolling speed.
