import Toybox.Graphics;
import Toybox.WatchUi;
import Toybox.Time;
import Toybox.Time.Gregorian;
import Toybox.Position;
import Toybox.Application.Properties;
import Toybox.Application.Storage;
import Toybox.Sensor;
import Toybox.SensorHistory;
import Toybox.Lang;
import Toybox.Math;
import Toybox.System;

import Sager;

const cTime = 0.0 - ((Gregorian.SECONDS_PER_HOUR * 6) + (Gregorian.SECONDS_PER_MINUTE * 10));
const cSteady = 17.0; // Pa/h dead-zone (0.17 hPa/h = 1.0 hPa/6h, Sager/WMO "slowly" boundary)
const cShowDetails = true;
const MINS_5 = (Gregorian.SECONDS_PER_MINUTE * 5);
const DIR_CONFIRM_SAMPLES = 4;
// Compass heading playback: the heading arrives with the 1 Hz sensor events, so
// the needle is animated by linearly interpolating between the last two samples on
// a clock delayed by HEADING_LAG_MS. This reproduces the native "smooth but follows
// a bit later" feel - constant-velocity glide (no stutter), tracks true wrist speed
// (no molasses). LAG must be >= the sensor sample interval so the playhead stays
// within the [prev, curr] segment during continuous motion.
const HEADING_LAG_MS = 1100.0;
// The sensor event interval; a sample after a rest glides in over this long
// instead of snapping.
const HEADING_SAMPLE_MS = 1000;
// Sensor.getInfo() blocks the UI thread ~90-125 ms on a fenix 8, so it is only a
// fallback, at most once a second, when the events stop carrying a heading.
const HEADING_POLL_AFTER_MS = 2000;
const HEADING_POLL_INTERVAL_MS = 1000;
// A requested frame that never arrived is forgotten after this long.
const FRAME_PENDING_STALE_MS = 1000;
const HEADING_NEW_SAMPLE_EPS = 0.5; // deg; rejects rest jitter and ignores no-op reads
const HEADING_MAX_GAP_MS = 4000.0;  // ms; stale/huge gap -> snap instead of interpolate
// Output low-pass applied to the interpolated value. The delay line already emits a
// continuously-moving 30 Hz signal, so this rounds the per-sample velocity kinks and
// damps sensor jitter WITHOUT freezing (input moves every frame). alpha per 33 ms
// tick: ~0.30 -> tau ~= 90 ms of extra, glassy lag. Raise toward 1.0 to disable.
const HEADING_OUT_ALPHA = 0.45;
const HEADING_REDRAW_THRESHOLD = 0.50;
const IDLE_REDRAW_INTERVAL_MS = 1000;
const CALENDAR_REFRESH_INTERVAL_MS = 60000;
const PRESSURE_REFRESH_INTERVAL_MS = 15000;
// Wrist sensor sheds accumulated body heat over a few minutes once removed.
const BIAS_HALF_LIFE_MS = 180000.0;
// Elevation on this watch is barometric whenever the altimeter is not GPS-calibrated,
// so feeding it back into the MSL reduction can cancel a real pressure fall. Gate on
// 10-minute anchors: 50 m/h is ~6 hPa/h, above even severe cyclogenesis (42 m/h) and
// far below hiking (200-800 m/h). Anchoring keeps the test at ~10 sigma of sensor
// noise; gating raw 2-minute samples sits at 2 sigma and random-walks ~1 hPa.
const ALT_SLEW_M_PER_H = 50.0;
const ALT_ANCHOR_SEC = 600;
// A short window is only read when the data actually covers this much of it.
// Extrapolating a thin window and then subtracting a full window of tide invents
// a front out of nothing: 20 min blown up to 3 h clears the threshold on tide alone.
const SHORT_WINDOW_MIN_COVERAGE = 0.8;
// Persistence is measured from the pressure record itself, not from a run counter.
const STEADY_LOOKBACK_SEC = 30 * 3600;
const STEADY_STEP_SEC = 1800;
const STEADY_BAND_PA = 150.0;

class SimplyWeatherView extends WatchUi.View {
    var mTime as Float = cTime;
    var mSteadyLimit as Float = cSteady;
    var mNorthSouth as Number = 1; // Northern hemisphere
    var mDefHemi as Number = 1; // Default hemisphere is Northern
    var mShowDetails as Boolean = true;
    var mNotMetricTemp as Boolean = false;

    var mDir as Number = 0;
    // Bearing in degrees at the moment mDir was confirmed. The Sager octant is taken
    // from this rather than from mDir: the 22.5 deg octant boundary lands on the
    // centre of the NNE bucket, so mapping 16 points down to 8 rotates the rose by
    // 11.25 deg. Reusing the confirmed instant keeps it to one debounce, not two.
    var mDirDeg as Float or Null = null;
    var mAcquiringGPS as Boolean = true;

    var mWindCalm as Boolean = false;
    var SHAKE_THRESHOLD = 1.0;
    var SHAKE_TIMEOUT = 3000; // debounce between shakes
    var lastShakeTime = 0;

    var mLastHeading as Float = 0.0;
    var mHasHeading as Boolean = false;
    // Two most recent raw heading keyframes (+ their System.getTimer() timestamps)
    // for the interpolating delay line. mLastHeading holds the smoothed output that
    // is rendered; mDispHeading is the low-pass accumulator (same value).
    var mPrevHeading as Float = 0.0;
    var mCurrHeading as Float = 0.0;
    var mPrevKeyMs as Number = 0;
    var mCurrKeyMs as Number = 0;
    var mPendingDir as Number = 0;
    var mPendingDirSamples as Number = 0;
    hidden var timer;

    var positioning_blink as Number = 0;
    var showImage as Boolean = true;
    var satelliteBitmap;
    var xSatelliteBitmap;
    var ySatelliteBitmap;
    var PrecipitationRain;
    var PrecipitationSnow;
    var xPrecipitationBitmap;
    var yPrecipitationBitmap;
    var arrowBitmap;

    var trend = 0;
    var currentPress = 0;
    // Null when the reading could not be reduced to sea level; currentPress still
    // carries the raw value for display.
    var mPressureMsl as Number or Null = null;
    var mSteadyHours = 0;
    // The measured daily cycle, cached by updateDailyProfile so the tide
    // correction can read the bins instead of a sinusoid fitted through them.
    hidden var mCycleBins as Array<Float> or Null = null;
    hidden var mCycleMask as Number = 0;
    hidden var mScanAt as Number = 0;
    // The thinned record kept between passes, oldest first: a watch keeps hours of
    // pressure record, a window needs a day.
    hidden var mRingWhen as Array<Number> = new Array<Number>[0];
    hidden var mRingMsl as Array<Float> = new Array<Float>[0];
    // Closed-day tide-free sea-level means and their local day numbers, oldest
    // first, and the tide-free reading they are compared against. All three feed
    // the calibrated forecast.
    hidden var mDayMeans as Array<Float> = [] as Array<Float>;
    hidden var mDayNumbers as Array<Number> = [] as Array<Number>;
    hidden var mMslTideFreePa as Float or Null = null;
    var mTemperatureText as String = "";
    var mWornBias as Float = 0.0;
    var mUnwornSinceMs as Number = -1;
    var mScreenLayout as Array<Numeric> or Null = null;
    var mCompassLabels as Array<String> = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"];
    var mTrendTextCache as Array<String> = [];
    var mPointTextCache as Array<String> = [];
    var mTickSin as Array<Float> = [];
    var mTickCos as Array<Float> = [];
    var mLabelSin as Array<Float> = [];
    var mLabelCos as Array<Float> = [];
    var mCachedMonth as Number = 1;
    var mLastCalendarRefreshMs as Number = -1;
    var mLastPressureRefreshMs as Number = -1;
    var mLastTemperatureRefreshMs as Number = -1;
    var mForceNextUpdate as Boolean = true;
    var mLastDrawnHeading as Float = 0.0;
    var mHasDrawnHeading as Boolean = false;
    var mLastIdleRedrawMs as Number = 0;
    // Latest info from the 1 Hz sensor events, so no frame has to call getInfo().
    var mSensorInfo as Sensor.Info or Null = null;
    var mLastEventHeadingMs as Number = -1;
    var mLastHeadingPollMs as Number = -1;
    // Frame pacing: one requested frame at a time, and at least as much idle time
    // after a frame as it took to draw, so buttons and the system always get a turn.
    var mFramePendingSinceMs as Number = -1;
    var mFrameEndMs as Number = 0;
    var mFrameCostMs as Number = 0;
    var mNewestPressureSec as Number = -1;

    var mCompassTextHeight as Number = -1;

    var mLastForecast = null;
    var mLastDir = null;
    var mLastHemisphere = null;
    var mLastForecastLine as String = "";
    var mLastForecastWidth as Number = -1;
    var mForecastFont = Graphics.FONT_LARGE;

    var mStoredWindIndex = null;
    var mStoredHemisphere = null;
    var mStoredForecast = null;
    var mStoredForecastNumber = null;
    var mHasFetchedGPSThisRun as Boolean = false;

    var trendStrings as Array<Lang.ResourceId> = [
        Rez.Strings.TrendS,
        Rez.Strings.TrendR,
        Rez.Strings.TrendF
    ] as Array<Lang.ResourceId>;

    var pointStrings as Array<Lang.ResourceId> = [
        Rez.Strings.C,
        Rez.Strings.N,
        Rez.Strings.NNE,
        Rez.Strings.NE,
        Rez.Strings.ENE,
        Rez.Strings.E,
        Rez.Strings.ESE,
        Rez.Strings.SE,
        Rez.Strings.SSE,
        Rez.Strings.S,
        Rez.Strings.SSW,
        Rez.Strings.SW,
        Rez.Strings.WSW,
        Rez.Strings.W,
        Rez.Strings.WNW,
        Rez.Strings.NW,
        Rez.Strings.NNW
    ] as Array<Lang.ResourceId>;

    function initializeTextCaches() as Void {
        if (mTrendTextCache.size() == 0) {
            for (var i = 0; i < trendStrings.size(); i++) {
                mTrendTextCache.add(WatchUi.loadResource((trendStrings as Array)[i] as Lang.ResourceId) as String);
            }
        }

        if (mPointTextCache.size() == 0) {
            for (var j = 0; j < pointStrings.size(); j++) {
                mPointTextCache.add(WatchUi.loadResource((pointStrings as Array)[j] as Lang.ResourceId) as String);
            }
        }
    }

    function initializeCompassTables() as Void {
        if (mTickSin.size() > 0) {
            return;
        }

        for (var i = 0; i < 16; i++) {
            var tickAngle = Math.toRadians(i * 22.5);
            mTickSin.add(Math.sin(tickAngle));
            mTickCos.add(Math.cos(tickAngle));
        }

        for (var j = 0; j < 8; j++) {
            var labelAngle = Math.toRadians(j * 45.0);
            mLabelSin.add(Math.sin(labelAngle));
            mLabelCos.add(Math.cos(labelAngle));
        }
    }

    function refreshCalendarMonth(force as Boolean) as Void {
        var nowMs = System.getTimer();
        if (!force && mLastCalendarRefreshMs >= 0 && (nowMs - mLastCalendarRefreshMs) < CALENDAR_REFRESH_INTERVAL_MS) {
            return;
        }

        var today = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        mCachedMonth = today.month;
        mLastCalendarRefreshMs = nowMs;
    }

    function tString(tr as Number) as String {
        if (mTrendTextCache.size() == 0) {
            initializeTextCaches();
        }

        var idx = tr.toNumber();
        if (idx < 0 || idx >= mTrendTextCache.size()) {
            return "";
        }

        return (mTrendTextCache as Array<String>)[idx];
    }

    function pString(dir as Number) as String {
        if (mPointTextCache.size() == 0) {
            initializeTextCaches();
        }

        var idx = dir.toNumber();
        if (idx < 0 || idx >= mPointTextCache.size()) {
            idx = 0;
        }

        return (mPointTextCache as Array<String>)[idx];
    }

    function getSettings() as Void {
        var temp;

        var deviceSettings = System.getDeviceSettings();
        mNotMetricTemp = deviceSettings.temperatureUnits != System.UNIT_METRIC;

        try {
            temp = Properties.getValue("Steady");
        }
        catch (ex) {
            temp = null;
        }
        // Sager's own dead zone is 0.17 hPa/h. Outside roughly a decade around it the
        // trend either never leaves "steady" or never enters it, so clamp rather than
        // trust a typo. Must match the watch face or the two apps disagree.
        if (temp == null) {
            mSteadyLimit = cSteady;
        } else {
            mSteadyLimit = (temp as Numeric).toFloat() * 100.0;
            if (mSteadyLimit < 5.0) { mSteadyLimit = 5.0; }
            else if (mSteadyLimit > 100.0) { mSteadyLimit = 100.0; }
        }
        try {
            temp = Properties.getValue("Time");
        }
        catch (ex) {
            temp = null;
        }
        if (temp == null) {
            mTime = cTime;
        } else {
            try {
                temp = (temp as Numeric).toFloat();
            }
            catch (ex) {
                temp = null;
            }
            mTime = (temp == null) ? cTime : (temp * -Gregorian.SECONDS_PER_HOUR - 10 * Gregorian.SECONDS_PER_MINUTE);
        }
        // Under an hour there is not enough record to fit a parabola to, and the tide
        // correction starts to dominate what is left.
        var minWindow = 0.0 - Gregorian.SECONDS_PER_HOUR.toFloat();
        if (mTime > minWindow) { mTime = minWindow; }

        try {
            temp = Properties.getValue("ShowDetails");
        }
        catch (ex) {
            temp = 1;
        }

        mShowDetails = (temp instanceof Number) ? (temp == 0) : cShowDetails;

        // Default is 1 North, 0 South
        try {
            temp = Properties.getValue("DefaultHemisphere");
        }
        catch (ex) {
            temp = 1;
        }
        temp = ((temp instanceof Number) ? temp : 1);
        mDefHemi = temp>0 ? 1 : 0;
        mNorthSouth = mDefHemi;

        // Recompute forecast on next update when settings change.
        mLastDir = null;
        mLastHemisphere = null;
        mLastForecast = null;
        mLastPressureRefreshMs = -1;
        mLastTemperatureRefreshMs = -1;
        mForceNextUpdate = true;
    }

    function initialize() {
        View.initialize();

        getSettings();
        initializeTextCaches();
        initializeCompassTables();
        refreshCalendarMonth(true);
    }

    function persistWindDirection(dir as Number) as Void {
        if (mStoredWindIndex == null || mStoredWindIndex != dir) {
            mStoredWindIndex = dir;
            Storage.setValue("windIndex", dir);
        }
    }

    function persistHemisphere(hemisphere as Number) as Void {
        if (mStoredHemisphere == null || mStoredHemisphere != hemisphere) {
            mStoredHemisphere = hemisphere;
            Storage.setValue("hemisphere", hemisphere);
        }
    }

    function persistForecastValues(forecastText as String, forecastNumber) as Void {
        if (mStoredForecast == null || mStoredForecast != forecastText) {
            mStoredForecast = forecastText;
            Storage.setValue("forecast", forecastText);
        }

        if (mStoredForecastNumber == null || mStoredForecastNumber != forecastNumber) {
            mStoredForecastNumber = forecastNumber;
            Storage.setValue("forecastNumber", forecastNumber);
        }
    }

    function wrapDelta(delta as Float) as Float {
        if (delta > 180.0) {
            delta -= 360.0;
        } else if (delta < -180.0) {
            delta += 360.0;
        }
        return delta;
    }

    // Record a new raw heading sample as the latest keyframe. Repeated identical
    // reads (the same 1 Hz sample seen by the 30 Hz timer) and sub-EPS jitter are
    // ignored so the interpolation segment isn't restarted spuriously.
    function pushRawHeading(raw as Float, nowMs as Number) as Void {
        if (!mHasHeading) {
            mLastHeading = raw;
            mPrevHeading = raw;
            mCurrHeading = raw;
            mPrevKeyMs = nowMs;
            mCurrKeyMs = nowMs;
            mHasHeading = true;
            return;
        }

        var d = wrapDelta(raw - mCurrHeading);
        if (d < 0.0) { d = -d; }
        if (d < HEADING_NEW_SAMPLE_EPS) {
            return;
        }

        mPrevHeading = mCurrHeading;
        mPrevKeyMs = ((nowMs - mCurrKeyMs) > HEADING_MAX_GAP_MS) ? nowMs - HEADING_SAMPLE_MS : mCurrKeyMs;
        mCurrHeading = raw;
        mCurrKeyMs = nowMs;
    }

    // Interpolate the displayed heading from a clock delayed by HEADING_LAG_MS,
    // sliding linearly across the last keyframe segment, then apply an output
    // low-pass. Linear interp removes the 1 Hz staircase; the low-pass rounds the
    // per-sample velocity kinks and damps jitter for a glassy, native-like glide.
    function advanceHeading(nowMs as Number) as Float {
        if (!mHasHeading) {
            return mLastHeading;
        }

        var target;
        var snap = false;
        var span = (mCurrKeyMs - mPrevKeyMs).toFloat();
        if (span <= 0.0 || span > HEADING_MAX_GAP_MS) {
            target = mCurrHeading;
            snap = true;
        } else {
            var playMs = nowMs.toFloat() - HEADING_LAG_MS;
            var t = (playMs - mPrevKeyMs.toFloat()) / span;
            if (t <= 0.0) {
                target = mPrevHeading;
            } else if (t >= 1.0) {
                target = mCurrHeading;
            } else {
                var seg = wrapDelta(mCurrHeading - mPrevHeading);
                target = myMod(mPrevHeading + seg * t, 360.0).toFloat();
            }
        }

        if (snap) {
            mLastHeading = target;
        } else {
            mLastHeading = myMod(mLastHeading + wrapDelta(target - mLastHeading) * HEADING_OUT_ALPHA, 360.0).toFloat();
        }
        return mLastHeading;
    }

    function headingDeltaAbs(a as Float, b as Float) as Float {
        var delta = wrapDelta(a - b);
        if (delta < 0.0) { delta = -delta; }
        return delta;
    }

    function headingToDirection(heading as Float) as Number {
        var normalized = myMod(heading, 360.0).toFloat();
        var bucket = ((normalized + 11.25) / 22.5).toLong();

        return ((bucket % 16) + 1).toNumber();
    }

    function updateDirectionWithHysteresis(heading as Float) as Boolean {
        var candidateDir = headingToDirection(heading);
        if (candidateDir == mDir) {
            mPendingDir = 0;
            mPendingDirSamples = 0;
            return false;
        }

        if (candidateDir != mPendingDir) {
            mPendingDir = candidateDir;
            mPendingDirSamples = 1;
        } else {
            mPendingDirSamples += 1;
        }

        if (mPendingDirSamples >= DIR_CONFIRM_SAMPLES) {
            mDir = mPendingDir;
            mDirDeg = myMod(heading, 360.0).toFloat();
            mPendingDir = 0;
            mPendingDirSamples = 0;
            persistWindDirection(mDir);
            Storage.setValue("windDeg", mDirDeg);
            return true;
        }

        return false;
    }

    function updateForecastFonts(dc as Dc, line as String, maxHalfWidth as Number) as Void {
        if (line == mLastForecastLine && maxHalfWidth == mLastForecastWidth) {
            return;
        }

        var font = Graphics.FONT_LARGE;
        while (font >= Graphics.FONT_XTINY && dc.getTextDimensions(line, font)[0] / 2 > maxHalfWidth) {
            font -= 1;
        }

        mForecastFont = font;

        mLastForecastLine = line;
        mLastForecastWidth = maxHalfWidth;
    }

    function refreshPressureTrendAndCurrent() as Void {
        var nowMoment = Time.now();
        var samples = new Array<SensorHistory.SensorSample>[0];
        var pressureIter = getPressureIterator();
        var oldest = null;

        if (pressureIter != null) {
            var firstSample = pressureIter.next();
            if (firstSample != null) {
                samples.add(firstSample as SensorHistory.SensorSample);

                var start = nowMoment.add(new Time.Duration(mTime.toNumber()));
                oldest = pressureIter.getOldestSampleTime();
                if (oldest == null || (start as Time.Moment).greaterThan(oldest as Time.Moment)) {
                    oldest = start;
                }

                var i = 0;
                var minus5Mins = new Time.Duration(-MINS_5);

                while (i < samples.size() && samples[i].when.greaterThan(oldest)) {
                    var sampleNextTime = samples[i].when.add(minus5Mins);
                    var nextSample = pressureIter.next();
                    if (nextSample == null) {
                        break;
                    }

                    samples.add(nextSample as SensorHistory.SensorSample);
                    i = samples.size() - 1;

                    while (samples[i].when.greaterThan(sampleNextTime) && samples[i].when.greaterThan(oldest)) {
                        var skipSample = pressureIter.next();
                        if (skipSample == null) {
                            break;
                        }
                        samples[i] = skipSample as SensorHistory.SensorSample;
                    }
                }
            }
        }

        var final = samples.size() - 1;

        // Track pressure range + quadratic regression (single-pass)
        var pressureMax = null;
        var pressureMin = null;
        var regN = 0;
        var regRef = 0.0;
        var regSx = 0.0;
        var regSx2 = 0.0;
        var regSx3 = 0.0;
        var regSx4 = 0.0;
        var regSy = 0.0;
        var regSxy = 0.0;
        var regSx2y = 0.0;
        // Independent short-window linear-fit accumulators for front detection.
        // The span each one actually covers is tracked so a thin window is not
        // extrapolated to its full length.
        var short3N = 0;
        var short3Sx = 0.0;
        var short3Sy = 0.0;
        var short3Sxy = 0.0;
        var short3Sx2 = 0.0;
        var short3Span = 0.0;
        var short15N = 0;
        var short15Sx = 0.0;
        var short15Sy = 0.0;
        var short15Sxy = 0.0;
        var short15Sx2 = 0.0;
        var short15Span = 0.0;
        var regSpan = 0.0;
        // Ages are measured from now, not from the newest sample, so a stale reading
        // shifts the fit the same way it does on the watch face.
        var t0 = nowMoment.value();

        // Reduce every sample to mean-sea-level before regression so altitude
        // changes (hike, cable car, bike, elevator) cancel and only genuine
        // weather drives the trend. Elevation arrays are newest-first, matching
        // the pressure samples, so a single forward index pairs them in one pass.
        var elevSeries = loadElevationSeries();
        var elevWhen = (elevSeries != null) ? ((elevSeries as Array)[0] as Array<Number>) : null;
        var elevAlt = (elevSeries != null) ? ((elevSeries as Array)[1] as Array<Float>) : null;
        var ei = 0;

        for (var m = 0; m <= final; m++) {
            var sd = (samples[m] as SensorHistory.SensorSample).data;
            if (sd != null) {
                var swhen = (samples[m] as SensorHistory.SensorSample).when.value();
                var pa = sd as Float;
                if (elevWhen != null && elevAlt != null) {
                    var ez = elevWhen as Array<Number>;
                    var ea = elevAlt as Array<Float>;
                    while (ei < ez.size() - 1 && ez[ei] > swhen) { ei += 1; }
                    pa = pa / mslFactor(altAtAnchor(ez, ea, ei, swhen));
                }
                if (pressureMax == null || pa > (pressureMax as Float)) {
                    pressureMax = pa;
                }
                if (pressureMin == null || pa < (pressureMin as Float)) {
                    pressureMin = pa;
                }
                var ageH = (t0 - swhen) / 3600.0;
                if (ageH > regSpan) { regSpan = ageH; }
                if (regN == 0) { regRef = pa; }
                var yNorm = pa - regRef;
                var xSq = ageH * ageH;
                regN += 1;
                regSx += ageH;
                regSx2 += xSq;
                regSx3 += xSq * ageH;
                regSx4 += xSq * xSq;
                regSy += yNorm;
                regSxy += ageH * yNorm;
                regSx2y += xSq * yNorm;

                // Independent short-window linear accumulators.
                if (ageH <= 3.0) {
                    short3N += 1;
                    short3Sx += ageH;
                    short3Sy += yNorm;
                    short3Sxy += ageH * yNorm;
                    short3Sx2 += xSq;
                    if (ageH > short3Span) { short3Span = ageH; }
                    if (ageH <= 1.5) {
                        short15N += 1;
                        short15Sx += ageH;
                        short15Sy += yNorm;
                        short15Sxy += ageH * yNorm;
                        short15Sx2 += xSq;
                        if (ageH > short15Span) { short15Span = ageH; }
                    }
                }
            }
        }

        // --- Trend calculation (quadratic regression) ---
        var windowHours = (-mTime) / Gregorian.SECONDS_PER_HOUR.toFloat();
        if (windowHours < 0.5) { windowHours = 0.5; }

        var pressureDiff = 0.0;
        var quadA = 0.0;
        var quadB = 0.0;
        var tideSpanH = windowHours;

        if (regN > 5) {
            var nf = regN.toFloat();
            var xMean = regSx / nf;

            var cx2 = regSx2 - regSx * regSx / nf;
            var cx4 = regSx4 - 4.0 * xMean * regSx3 + 6.0 * xMean * xMean * regSx2 - 3.0 * nf * xMean * xMean * xMean * xMean;
            var cxy = regSxy - regSx * regSy / nf;
            var cx2y = regSx2y - 2.0 * xMean * regSxy + xMean * xMean * regSy;

            if (cx2 > 0.001) {
                quadB = cxy / cx2;
            }
            var denomQ = nf * cx4 - cx2 * cx2;
            if (denomQ > 0.001 || denomQ < -0.001) {
                quadA = (nf * cx2y - regSy * cx2) / denomQ;
            }

            pressureDiff = windowHours * (quadA * (2.0 * xMean - windowHours) - quadB);
        } else if (final >= 0) {
            var pNewest = null;
            var pOldest = null;
            for (var k = 0; k <= final; k++) {
                var sk = samples[k] as SensorHistory.SensorSample;
                if (sk.data != null) {
                    pNewest = mslReduce(sk.data as Float, sk.when.value(), elevWhen, elevAlt);
                    break;
                }
            }
            for (var l = final; l >= 0; l--) {
                var sl = samples[l] as SensorHistory.SensorSample;
                if (sl.data != null) {
                    pOldest = mslReduce(sl.data as Float, sl.when.value(), elevWhen, elevAlt);
                    break;
                }
            }
            if (pNewest != null && pOldest != null) {
                pressureDiff = (pNewest as Float) - (pOldest as Float);
                // The endpoint fallback spans only the data present, so the tide term
                // must span the same.
                tideSpanH = regSpan;
                if (tideSpanH < 0.000001) { tideSpanH = 0.000001; }
            }
        }

        // --- Atmospheric tide correction (S2 + S1, local solar time) ---
        var timeInfo = Gregorian.info(nowMoment, Time.FORMAT_SHORT);
        var hourNow = timeInfo.hour.toFloat() + timeInfo.min.toFloat() / 60.0 + getSolarShiftHours();
        var latDeg = getLatitude();
        var tideAmp = Sager.s2Amplitude(latDeg);
        // The site's own daily cycle where it is known, the zonal climatology
        // until then: S1 is thermal, so a latitude mean is only ever a stand-in.
        // The widget carried this learner without ever calling it, and so ran on
        // the table while the watch face ran on the measurement.
        var newestWhenSec = null;
        var newestMsl = null;
        if (final >= 0) {
            for (var q = 0; q <= final; q++) {
                var sq = samples[q] as SensorHistory.SensorSample;
                if (sq.data != null) {
                    newestWhenSec = sq.when.value();
                    newestMsl = mslReduce(sq.data as Float, newestWhenSec as Number, elevWhen, elevAlt);
                    break;
                }
            }
        }
        var s1 = updateDailyProfile(nowMoment.value(), hourNow, tideAmp, elevWhen, elevAlt);
        pressureDiff = pressureDiff - (tidePa(hourNow, tideAmp, s1) - tidePa(hourNow - tideSpanH, tideAmp, s1));

        var scaledLimit = Sager.windowLimitPa(windowHours, mSteadyLimit, windowHours);

        trend = 0;
        if (pressureDiff > scaledLimit) {
            trend = 1;
        } else if ((pressureDiff + scaledLimit) < 0) {
            trend = 2;
        }

        // --- Shorter windows for early onset ---
        // Fitted independently of the 6 h parabola so a poorly-conditioned long fit
        // cannot fabricate a front, and so a fast-arriving front is not diluted by
        // the quiet hours ahead of it. Verified to cut warning lag by 0.75-1.75 h.
        if (trend == 0) {
            var d3 = shortWindowDiff(short3N, short3Sx, short3Sy, short3Sxy, short3Sx2,
                                     short3Span, 3.0, hourNow, tideAmp, s1);
            if (d3 != null) {
                var lim3 = Sager.windowLimitPa(3.0, mSteadyLimit, windowHours);
                if ((d3 as Float) > lim3) {
                    trend = 1;
                } else if ((d3 as Float) < -lim3) {
                    trend = 2;
                }
            }
        }
        if (trend == 0) {
            var d15 = shortWindowDiff(short15N, short15Sx, short15Sy, short15Sxy, short15Sx2,
                                      short15Span, 1.5, hourNow, tideAmp, s1);
            if (d15 != null) {
                var lim15 = Sager.windowLimitPa(1.5, mSteadyLimit, windowHours);
                if ((d15 as Float) > lim15) {
                    trend = 1;
                } else if ((d15 as Float) < -lim15) {
                    trend = 2;
                }
            }
        }

        // --- Trend hysteresis: quick to alarm, slow to clear ---
        var prevTrend = Storage.getValue("pT");
        if (prevTrend != null && (prevTrend as Number) != 0 && trend == 0) {
            var absDiff = pressureDiff;
            if (absDiff < 0) { absDiff = -absDiff; }
            if (absDiff > scaledLimit * 0.6) {
                trend = prevTrend as Number;
            }
        }

        // --- Front passage detection ---
        if (prevTrend != null && (prevTrend as Number) == 2 && trend == 0 && regN > 5) {
            var xMean = regSx / regN.toFloat();
            var slopeNow = quadB - 2.0 * quadA * xMean;
            if (slopeNow < 0) {
                trend = 1;
            }
        }

        // Persist what was actually shown, after the promotion above.
        Storage.setValue("pT", trend);

        // One reduction for everything: the number shown, the trend and the rain
        // model all reduce through the same gated altitude, so they cannot
        // disagree. With no altitude at all the reading cannot be reduced, and the
        // forecaster is told so: raw station pressure at altitude reads as a deep
        // low and would apply a permanent two-code pessimism.
        var current = 0.0;
        if (final >= 0) {
            for (var n = 0; n <= final; n++) {
                if ((samples[n] as SensorHistory.SensorSample).data != null) {
                    current = (samples[n] as SensorHistory.SensorSample).data;
                    break;
                }
            }
        }
        var mslNow = (elevWhen != null) ? newestMsl : null;
        mPressureMsl = (mslNow != null) ? Math.round((mslNow as Float) / 100.0).toNumber() : null;
        currentPress = (mPressureMsl != null)
            ? (mPressureMsl as Number)
            : Math.round((current as Float) / 100.0).toNumber();

        // The calibrated model measures anomalies of a few hundred pascals against
        // tide-free day means, so it needs the unrounded reduction with the tide
        // taken out, or the daily cycle becomes a daily swing in the rain chance.
        mMslTideFreePa = null;
        if (mslNow != null && newestWhenSec != null) {
            var solarThen = hourNow - (nowMoment.value() - (newestWhenSec as Number)).toFloat() / 3600.0;
            mMslTideFreePa = ((mslNow as Float) - tidePa(solarThen, tideAmp, s1)).toFloat();
        }

        // --- Persistence tracking (measured from the pressure record) ---
        mSteadyHours = measureSteadyHours(nowMoment.value());
    }

    function refreshForecast(month as Number) as Void {
        // Fractional month (day-level) so the forecaster's seasonal ramp is smooth.
        var dayInfo = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        var monthF = month.toFloat() + (dayInfo.day.toFloat() - 1.0) / 30.4;
        // Calm mode zeroes mDir, which means "no bearing to use", not "wind from north".
        var bearing = (mWindCalm || mDir == 0) ? null : mDirDeg;

        // The calibrated model once the ring can answer, the wind-aware table until
        // then. The table separates wet hours from dry ones no better than a coin
        // flip on the reference archive, so it is a stand-in for the first fortnight
        // rather than a second opinion.
        var today = (Time.now().value() + System.getClockTime().timeZoneOffset) / 86400;
        var calibrated = Sager.CalibratedForecast(mMslTideFreePa, mDayMeans, mDayNumbers, today);
        mLastForecast = (calibrated != null)
            ? calibrated
            : Sager.WeatherForecast(mPressureMsl, monthF, bearing, trend, mNorthSouth, mSteadyHours);

        var forecast = mLastForecast as Array;

        mLastDir = mDir;
        mLastHemisphere = mNorthSouth;
        persistForecastValues(((forecast as Array)[0] == null) ? "" : (forecast as Array)[0].toString(), (forecast as Array)[1]);

        // Force one-time font re-fit when forecast text changes
        mLastForecastLine = "";
        mLastForecastWidth = -1;
    }
    
    function onSensor(sensorInfo as Sensor.Info) as Void {
        mSensorInfo = sensorInfo;
        if (sensorInfo has :heading && sensorInfo.heading != null) {
            var nowMs = System.getTimer();
            pushRawHeading(Math.toDegrees(sensorInfo.heading).toFloat(), nowMs);
            mLastEventHeadingMs = nowMs;
        }

        // Shake detection from processed accelerometer data
        if (sensorInfo has :accel && sensorInfo.accel != null) {
            var accelData = sensorInfo.accel as Array<Numeric>;
            var x = accelData[0] / 1000.0;
            var y = accelData[1] / 1000.0;
            var z = accelData[2] / 1000.0;

            var accelMagnitude = Math.sqrt(x * x + y * y + z * z);
            var delta = accelMagnitude - 1.0;
            if (delta < 0) { delta = -delta; }

            if (delta > SHAKE_THRESHOLD) {
                if (System.getTimer() - lastShakeTime > SHAKE_TIMEOUT) {
                    lastShakeTime = System.getTimer();
                    mWindCalm = !mWindCalm;
                    Storage.setValue("windCalm", mWindCalm);
                    if (mWindCalm) {
                        mDir = 0;
                        mDirDeg = null;
                        mPendingDir = 0;
                        mPendingDirSamples = 0;
                        persistWindDirection(mDir);
                        Storage.deleteValue("windDeg");
                    }
                    mForceNextUpdate = true;
                }
            }
        }
    }

    function onPosition(positionInfo as Position.Info) as Void {
        if (positionInfo != null && positionInfo.position != null) {
            var degrees = positionInfo.position.toDegrees();
            var lat = degrees[0];
            mNorthSouth = lat >= 0 ? 1 : 0;
            // Latitude is stored raw; both tide harmonics are derived from it.
            Storage.setValue("latDeg", (lat as Double).toFloat());
            Storage.setValue("lonDeg", (degrees[1] as Double).toFloat());
        } else {
            mNorthSouth = mDefHemi;
        }

        persistHemisphere(mNorthSouth);

        mAcquiringGPS = false;
        mForceNextUpdate = true;
    }

    function onLayout(dc as Dc) as Void {
        mScreenLayout = getLayout(dc.getHeight());
        var layouts = mScreenLayout as Array<Numeric>;

        if (satelliteBitmap == null) {
            satelliteBitmap = WatchUi.loadResource(Rez.Drawables.Satellite);
        }
        xSatelliteBitmap = (dc.getWidth() - satelliteBitmap.getWidth()) / 2;
        ySatelliteBitmap = (dc.getHeight() - satelliteBitmap.getHeight()) / 2 + layouts[6];

        if (PrecipitationRain == null) {
            PrecipitationRain = WatchUi.loadResource(Rez.Drawables.PrecipitationRain);
        }
        if (PrecipitationSnow == null) {
            PrecipitationSnow = WatchUi.loadResource(Rez.Drawables.PrecipitationSnow);
        }
        xPrecipitationBitmap = (dc.getWidth() - PrecipitationRain.getWidth()) / 2 + layouts[7];
        yPrecipitationBitmap = (dc.getHeight() - PrecipitationRain.getHeight()) / 2 + layouts[8];

        if (arrowBitmap == null) {
            arrowBitmap = WatchUi.loadResource(Rez.Drawables.CompassArrow);
        }

        mCompassTextHeight = dc.getFontHeight(Graphics.FONT_SYSTEM_XTINY);

        // Trigger one-time font recalculation after layout changes.
        mLastForecastWidth = -1;
    }

    function onUpdate(dc as Dc) as Void {
        var frameStartMs = System.getTimer();
        // Clear screen and prepare drawing
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_BLACK);
        dc.clear();
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);

        refreshCalendarMonth(false);
        var month = mCachedMonth;
        var mCentre = dc.getWidth() / 2;
        var layouts = mScreenLayout;
        if (layouts == null) {
            layouts = getLayout(dc.getHeight());
            mScreenLayout = layouts;
        }

        // --- Compass + Heading ---
        // The interpolating delay line is advanced in onTimer; render its current
        // output here so the needle keeps gliding between 1 Hz sensor samples.
        var sensorInfo = mSensorInfo;
        var smoothedHeading = mLastHeading;

        if (!mWindCalm) {
            updateDirectionWithHysteresis(smoothedHeading);
        }

        drawCompass(dc, smoothedHeading);
        mLastDrawnHeading = smoothedHeading;
        mHasDrawnHeading = true;

        dc.drawText(mCentre, layouts[0], Graphics.FONT_TINY, pString(mDir), Graphics.TEXT_JUSTIFY_CENTER);

        // --- Pressure/trend refresh, on its own cadence ---
        // Must not hang off wind direction: in calm mode mDir never changes, which
        // otherwise froze pressure, trend and forecast for the whole session.
        // The full walk stalls the needle for a few hundred ms, so it runs only
        // when the barometer has logged a new sample (every few minutes).
        var nowMs = System.getTimer();
        var pressureRefreshed = false;
        if (mLastPressureRefreshMs < 0 || (nowMs - mLastPressureRefreshMs) >= PRESSURE_REFRESH_INTERVAL_MS) {
            mLastPressureRefreshMs = nowMs;
            var newestSec = newestPressureSec();
            if (mNewestPressureSec < 0 || newestSec != mNewestPressureSec) {
                refreshPressureTrendAndCurrent();
                mNewestPressureSec = newestSec;
                pressureRefreshed = true;
            }
        }

        // --- Forecast Update ---
        if (pressureRefreshed || mLastDir != mDir || mLastHemisphere != mNorthSouth || mLastForecast == null) {
            refreshForecast(month);
        }

        // --- Temperature refresh (decoupled from wind/forecast) ---
        if (mLastTemperatureRefreshMs < 0 || (nowMs - mLastTemperatureRefreshMs) >= PRESSURE_REFRESH_INTERVAL_MS) {
            mTemperatureText = getTemperature(sensorInfo);
            mLastTemperatureRefreshMs = nowMs;
        }

        // --- Pressure, Temperature and Trend Display ---
        if (mShowDetails) {
            var trendText = tString(trend);
            dc.drawText(mCentre, layouts[1], Graphics.FONT_SYSTEM_XTINY, mTemperatureText + " | " + currentPress.toString() + " hPa | " + trendText, Graphics.TEXT_JUSTIFY_CENTER);
        }

        var forecast = (mLastForecast != null) ? (mLastForecast as Array) : ["", 0, 0];
        var forecastLine = (forecast[0] == null) ? "" : forecast[0].toString();
        var precipChance = (forecast[2] == null) ? "0" : forecast[2].toString();

        // Forecast Drawing with Adaptive Font
        var sw2 = mCentre - layouts[5];
        updateForecastFonts(dc, forecastLine, sw2);
        dc.drawText(mCentre, layouts[2], mForecastFont, forecastLine, Graphics.TEXT_JUSTIFY_CENTER);
        dc.drawText(mCentre - 15, layouts[4], mForecastFont, precipChance + "%", Graphics.TEXT_JUSTIFY_CENTER);
        
        var winter = (mNorthSouth == 1)
                                        ? (month == 12 || month <= 2)   // Northern hemisphere: Dec-Feb
                                        : (month >= 6 && month <= 8);   // Southern hemisphere: Jun-Aug

        var precipitationBitmap = winter ? PrecipitationSnow : PrecipitationRain;
        dc.drawBitmap(xPrecipitationBitmap, yPrecipitationBitmap, precipitationBitmap);

        // Satellite Blinking Icon
        if (mAcquiringGPS && showImage) {
            dc.drawBitmap(xSatelliteBitmap, ySatelliteBitmap, satelliteBitmap);
        }

        mFrameEndMs = System.getTimer();
        mFrameCostMs = mFrameEndMs - frameStartMs;
        mFramePendingSinceMs = -1;
    }

    // When the barometer logged its newest sample, 0 with no record: a cheap way
    // to tell whether the full pressure walk has anything new to say.
    hidden function newestPressureSec() as Number {
        var it = getPressureIterator();
        if (it == null) { return 0; }
        var newest = it.getNewestSampleTime();
        return (newest != null) ? (newest as Time.Moment).value() : 0;
    }

    function onHide() as Void {
        if (timer != null) {
            timer.stop();
            timer = null;
        }

        Sensor.enableSensorEvents(null);

        Position.enableLocationEvents(Position.LOCATION_DISABLE, null);
    }

    function onShow() as Void {
        timer = new Timer.Timer();
        timer.start(method(:onTimer), 33, true);

        refreshCalendarMonth(true);

        var storedDir = Storage.getValue("windIndex");
        if (storedDir != null && storedDir has :toNumber) {
            mDir = storedDir.toNumber();
            mStoredWindIndex = mDir;
            var storedDeg = Storage.getValue("windDeg");
            mDirDeg = (storedDeg != null) ? (storedDeg as Float) : null;
        }

        var storedCalm = Storage.getValue("windCalm");
        mWindCalm = (storedCalm != null && storedCalm == true);

        var hasStoredHemisphere = false;
        var storedHemisphere = Storage.getValue("hemisphere");
        if (storedHemisphere != null && storedHemisphere has :toNumber) {
            var hemi = storedHemisphere.toNumber();
            if (hemi == 0 || hemi == 1) {
                mNorthSouth = hemi;
                mStoredHemisphere = hemi;
                hasStoredHemisphere = true;
            }
        }
        if (!hasStoredHemisphere) {
            mNorthSouth = mDefHemi;
        }

        mPendingDir = 0;
        mPendingDirSamples = 0;
        mLastDir = null;
        mLastHemisphere = null;
        mLastForecast = null;
        mLastPressureRefreshMs = -1;
        mLastTemperatureRefreshMs = -1;
        mHasHeading = false;
        mHasDrawnHeading = false;
        mForceNextUpdate = true;
        mLastIdleRedrawMs = 0;
        mSensorInfo = null;
        mLastEventHeadingMs = -1;
        mLastHeadingPollMs = -1;
        mFramePendingSinceMs = -1;
        mFrameCostMs = 0;
        mNewestPressureSec = -1;

        Sensor.enableSensorEvents(method(:onSensor));

        if (!mHasFetchedGPSThisRun) {
            var optionsGPS = {
                :acquisitionType => Position.LOCATION_ONE_SHOT // only one fix needed
            };

            if (Position has :hasConfigurationSupport) {
                if ((Position has :CONFIGURATION_SAT_IQ) && (Position.hasConfigurationSupport(Position.CONFIGURATION_SAT_IQ))) {
                    optionsGPS[:configuration] = Position.CONFIGURATION_SAT_IQ;
                } else if ((Position has :CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1_L5) && (Position.hasConfigurationSupport(Position.CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1_L5))) {
                    optionsGPS[:configuration] = Position.CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1_L5;
                } else if ((Position has :CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1) && (Position.hasConfigurationSupport(Position.CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1))) {
                    optionsGPS[:configuration] = Position.CONFIGURATION_GPS_GLONASS_GALILEO_BEIDOU_L1;
                } else if ((Position has :CONFIGURATION_GPS_GLONASS) && (Position.hasConfigurationSupport(Position.CONFIGURATION_GPS_GLONASS))) {
                    optionsGPS[:configuration] = Position.CONFIGURATION_GPS_GLONASS;
                }
            } else {
                optionsGPS[:configuration] = Position.LOCATION_ONE_SHOT;
            }

            try {
                Position.enableLocationEvents(optionsGPS, method(:onPosition));
            } catch (ex) {
                Position.enableLocationEvents(Position.LOCATION_ONE_SHOT, method(:onPosition));
            }

            positioning_blink = 0;
            showImage = true;
            mAcquiringGPS = true;
            mHasFetchedGPSThisRun = true;
        } else {
            mAcquiringGPS = false;
        }
    }

    function onTimer() as Void {
        var blinkChanged = false;
        positioning_blink += 1;

        if (positioning_blink == 15) {
            positioning_blink = 0;
            showImage = !showImage;
            blinkChanged = true;
        }

        var nowMs = System.getTimer();
        var shouldUpdate = mForceNextUpdate;

        if ((mLastEventHeadingMs < 0 || (nowMs - mLastEventHeadingMs) > HEADING_POLL_AFTER_MS)
            && (mLastHeadingPollMs < 0 || (nowMs - mLastHeadingPollMs) >= HEADING_POLL_INTERVAL_MS)) {
            mLastHeadingPollMs = nowMs;
            var sensorInfo = Sensor.getInfo();
            mSensorInfo = sensorInfo;
            if (sensorInfo has :heading && sensorInfo.heading != null) {
                pushRawHeading(Math.toDegrees(sensorInfo.heading).toFloat(), nowMs);
            }
        }
        if (mHasHeading) {
            var smoothed = advanceHeading(nowMs);
            if (!mHasDrawnHeading || headingDeltaAbs(smoothed, mLastDrawnHeading) >= HEADING_REDRAW_THRESHOLD) {
                shouldUpdate = true;
            }
        }

        if (blinkChanged && mAcquiringGPS) {
            shouldUpdate = true;
        }

        if (!shouldUpdate && (mLastIdleRedrawMs == 0 || (nowMs - mLastIdleRedrawMs) >= IDLE_REDRAW_INTERVAL_MS)) {
            shouldUpdate = true;
        }

        if (shouldUpdate && frameDue(nowMs)) {
            mForceNextUpdate = false;
            mLastIdleRedrawMs = nowMs;
            mFramePendingSinceMs = nowMs;
            WatchUi.requestUpdate();
        }
    }

    // A new frame only once the last one is drawn and the watch has had as long
    // again for itself: a frame queued behind a slow one is what starved the
    // buttons, and drawing slower than 30 Hz looks the same.
    hidden function frameDue(nowMs as Number) as Boolean {
        if (mFramePendingSinceMs >= 0 && (nowMs - mFramePendingSinceMs) < FRAME_PENDING_STALE_MS) {
            return false;
        }
        return (nowMs - mFrameEndMs) >= mFrameCostMs;
    }

// 42mm
(:round_240)
    function getLayout(height as Number) as Array<Numeric> {
        return [47, 70, 90, 125, 160, 12, 90, 40, 60];
    }

// 47mm solar
(:round_260)
    function getLayout(height as Number) as Array<Numeric> {
        return [47, 71, 95, 130, 170, 12, 92, 37, 60];
    }

// 51mm solar
(:round_280)
    function getLayout(height as Number) as Array<Numeric> {
        return [47, 71, 95, 130, 175, 12, 95, 40, 56];
    }

// 43mm AMOLED
(:round_416)
    function getLayout(height as Number) as Array<Numeric> {
        return [47, 90, 125, 190, 260, 20, 140, 65, 85];
    }

// 47/51mm AMOLED
(:round_454)
    function getLayout(height as Number) as Array<Numeric> {
        return [47, 110, 145, 210, 285, 20, 150, 75, 95];
    }

    function getPressureIterator() as SensorHistory.SensorHistoryIterator or Null {
        // Check device for SensorHistory compatibility
        if ((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getPressureHistory)) {
            return SensorHistory.getPressureHistory({:order => SensorHistory.ORDER_NEWEST_FIRST});
        }

        return null;
    }

    // ── Learned daily cycle and daily means ────────────────────────────────
    // Both come out of the watch's own pressure record, never out of the moments
    // this app happened to run, so they keep learning through an activity, a night
    // with the screen off, or a week of nobody looking. Each pass reads only the
    // record newer than what it kept, folds the hours whose ±12 h window has closed
    // since the last pass over kept + new, adds the new samples to their day, and
    // keeps the last LEARN_RING_SEC: a watch's record can be shorter than one
    // window. Returns the daily cycle as a sinusoid, the learned one or the
    // latitude table's.
    hidden function updateDailyProfile(nowSec as Number, solarHourNow as Float, s2Amp as Float,
                                       elevWhen as Array<Number> or Null,
                                       elevAlt as Array<Float> or Null) as Array<Float> {
        if (mCycleBins == null) { loadProfile(); }
        var lat = getLatitude();
        if ((nowSec - mScanAt) < Sager.LEARN_SCAN_SEC) { return cycleS1(lat); }

        var lastCentre = Storage.getValue("dpC");
        if (!(lastCentre instanceof Number)) { lastCentre = 0; }
        // A move keeps the cycle but skips the windows that straddle the journey,
        // since their mean would average two places.
        if (lat != null) {
            var prevLat = Storage.getValue("dpLat");
            if (prevLat == null || Sager.profileMoved(lat, getLongitude(), prevLat, Storage.getValue("dpLon"))) {
                if (prevLat != null) {
                    var resume = nowSec + Sager.LEARN_LAG_SEC - 3600;
                    if (resume > (lastCentre as Number)) { lastCentre = resume; }
                }
                Storage.setValue("dpLat", lat);
                Storage.setValue("dpLon", getLongitude());
            }
        }

        var kept = mRingWhen.size();
        var fromSec = (kept > 0) ? mRingWhen[kept - 1] + Sager.LEARN_DECIMATE_SEC : 0;
        var record = readRecord(fromSec, nowSec, elevWhen, elevAlt);
        var when = null;
        var msl = null;
        if (record != null) {
            when = (record as Array)[0] as Array<Number>;
            msl = (record as Array)[1] as Array<Float>;
            mRingWhen.addAll(when);
            mRingMsl.addAll(msl);
        }
        // Folded before the prune, so a cold start on a device that keeps days of
        // record still fills the profile in one pass.
        if (mRingWhen.size() > 0) {
            lastCentre = foldCycle(mRingWhen, mRingMsl, lastCentre as Number, nowSec, solarHourNow, s2Amp);
        }
        if (when != null) {
            foldDailyMeans(when as Array<Number>, msl as Array<Float>, nowSec, solarHourNow, s2Amp, cycleS1(lat));
        }
        var first = 0;
        var n = mRingWhen.size();
        while (first < n && mRingWhen[first] < nowSec - Sager.LEARN_RING_SEC) { first += 1; }
        if (first > 0) {
            mRingWhen = mRingWhen.slice(first, n) as Array<Number>;
            mRingMsl = mRingMsl.slice(first, n) as Array<Float>;
        }
        mScanAt = nowSec;
        Storage.setValue("dpB", mCycleBins);
        Storage.setValue("dpM", mCycleMask);
        Storage.setValue("dpC", lastCentre);
        Storage.setValue("dpScan", nowSec);
        Storage.setValue("rgW", mRingWhen);
        Storage.setValue("rgV", mRingMsl);
        return cycleS1(lat);
    }

    // Once per view: the learner's state lives in members between passes.
    hidden function loadProfile() as Void {
        if (!(Storage.getValue("dpC") instanceof Number)) {
            // First run of this learner: what the old one stored was sampled when
            // the app ran, which is exactly what this one no longer trusts.
            var stale = ["dpRt", "dpRv", "dpScan", "dmV", "dmD", "dmS", "dmN", "dmF", "dmL"];
            for (var k = 0; k < stale.size(); k++) { Storage.deleteValue(stale[k]); }
        }
        var stored = Storage.getValue("dpB");
        var mask = Storage.getValue("dpM");
        if (stored instanceof Array && (stored as Array).size() == 24 && mask instanceof Number) {
            mCycleBins = stored as Array<Float>;
            mCycleMask = mask as Number;
        } else {
            var bins = new Array<Float>[24];
            for (var i = 0; i < 24; i++) { bins[i] = 0.0; }
            mCycleBins = bins;
            mCycleMask = 0;
        }
        var means = Storage.getValue("dmV");
        var days = Storage.getValue("dmK");
        if (means instanceof Array && days instanceof Array && (means as Array).size() == (days as Array).size()) {
            mDayMeans = means as Array<Float>;
            mDayNumbers = days as Array<Number>;
        }
        var scanAt = Storage.getValue("dpScan");
        mScanAt = (scanAt instanceof Number) ? scanAt as Number : 0;
        var ringWhen = Storage.getValue("rgW");
        var ringMsl = Storage.getValue("rgV");
        if (ringWhen instanceof Array && ringMsl instanceof Array && (ringWhen as Array).size() == (ringMsl as Array).size()) {
            mRingWhen = ringWhen as Array<Number>;
            mRingMsl = ringMsl as Array<Float>;
        }
    }

    hidden function cycleS1(lat as Float or Null) as Array<Float> {
        var s1 = Sager.learnedS1(mCycleBins as Array<Float>, mCycleMask);
        return (s1 != null) ? s1 as Array<Float> : Sager.s1Tide(lat);
    }

    // The pressure record from `fromSec` on (all of it for 0), reduced to sea
    // level and thinned to one sample per LEARN_DECIMATE_SEC, oldest first, as
    // [when[], msl[]]. Null when the device keeps no record or it is empty.
    hidden function readRecord(fromSec as Number, nowSec as Number,
                               elevWhen as Array<Number> or Null,
                               elevAlt as Array<Float> or Null) as Array or Null {
        if (!((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getPressureHistory))) {
            return null;
        }
        var it = (fromSec > 0)
            ? SensorHistory.getPressureHistory({
                  :period => new Time.Duration(nowSec - fromSec + Sager.LEARN_DECIMATE_SEC),
                  :order => SensorHistory.ORDER_NEWEST_FIRST
              })
            : SensorHistory.getPressureHistory({:order => SensorHistory.ORDER_NEWEST_FIRST});

        var whenArr = new Array<Number>[0];
        var mslArr = new Array<Float>[0];
        var acceptBefore = null;
        var guard = 0;
        // Both series run newest-first, so one forward index pairs them.
        var ei = 0;
        var s = it.next();
        while (s != null && guard < 4000 && whenArr.size() < 500) {
            guard += 1;
            var d = s.data;
            if (d != null) {
                var swhen = s.when.value();
                if (swhen < fromSec) { break; }
                if (acceptBefore == null || swhen <= (acceptBefore as Number)) {
                    acceptBefore = swhen - Sager.LEARN_DECIMATE_SEC;
                    var pa = d as Float;
                    if (elevWhen != null && elevAlt != null && (elevWhen as Array<Number>).size() > 0) {
                        var ez = elevWhen as Array<Number>;
                        while (ei < ez.size() - 1 && ez[ei] > swhen) { ei += 1; }
                        pa = pa / mslFactor(altAtAnchor(ez, elevAlt as Array<Float>, ei, swhen));
                    }
                    whenArr.add(swhen);
                    mslArr.add(pa);
                }
            }
            s = it.next();
        }

        var n = whenArr.size();
        if (n == 0) { return null; }
        // Oldest first: the running averages weight whatever arrives last, so
        // walking the record backwards would leave them trusting the oldest day most.
        var ascWhen = new Array<Number>[n];
        var ascMsl = new Array<Float>[n];
        for (var i = 0; i < n; i++) {
            ascWhen[i] = whenArr[n - 1 - i];
            ascMsl[i] = mslArr[n - 1 - i];
        }
        return [ascWhen, ascMsl];
    }

    // Fold in every hour whose ±12 h window has closed since `lastCentre`, at most
    // one an hour, and return the newest centre taken. A window with a hole in it
    // is skipped, and so is one the record does not yet cover to both ends; that
    // one is taken on a later pass.
    hidden function foldCycle(w as Array<Number>, v as Array<Float>, lastCentre as Number,
                              nowSec as Number, solarHourNow as Float, s2Amp as Float) as Number {
        var n = w.size();
        // holes[i]: gaps wider than LEARN_MAX_GAP_SEC among the first i+1 samples.
        var holes = new Array<Number>[n];
        holes[0] = 0;
        for (var i = 1; i < n; i++) {
            holes[i] = holes[i - 1] + (((w[i] - w[i - 1]) > Sager.LEARN_MAX_GAP_SEC) ? 1 : 0);
        }
        var minSpan = (Sager.LEARN_WINDOW_SEC * Sager.LEARN_MIN_COVERAGE).toNumber();
        var taken = lastCentre;
        var lo = 0;
        var hi = -1;
        // The window's sum slides with it, taken about the first sample so single
        // precision keeps the pascals: re-adding each window from scratch is what a
        // first pass over days of record cannot afford inside the watchdog.
        var ref = v[0];
        var sum = 0.0;
        // Time ascends with the index, so both bounds only ever move forward.
        for (var c = 0; c < n; c++) {
            var tc = w[c];
            while (hi + 1 < n && w[hi + 1] <= tc + Sager.LEARN_LAG_SEC) {
                hi += 1;
                sum += v[hi] - ref;
            }
            while (lo <= hi && w[lo] < tc - Sager.LEARN_LAG_SEC) {
                sum -= v[lo] - ref;
                lo += 1;
            }
            if ((tc - taken) < 3600) { continue; }
            if ((w[hi] - w[lo]) < minSpan || holes[hi] != holes[lo]) { continue; }
            var solarHour = solarHourNow - (nowSec - tc).toFloat() / 3600.0;
            var mean = ref + sum / (hi - lo + 1).toFloat();
            mCycleMask = Sager.foldResidual(mCycleBins as Array<Float>, mCycleMask, solarHour,
                                            Sager.residualPa(v[c], mean, solarHour, s2Amp));
            taken = tc;
        }
        return taken;
    }

    // ── Daily mean pressure ring ───────────────────────────────────────────
    // The calibrated forecast compares today against the last few weeks, which is
    // far deeper than the sensor record reaches, so each closed day is kept as one
    // float and its day number. Samples go in with the daily cycle removed, so a
    // day the record covers for only twelve hours is not tilted toward whichever
    // twelve they were. A day closes when a sample from a later day arrives.
    hidden function foldDailyMeans(w as Array<Number>, v as Array<Float>, nowSec as Number,
                                   solarHourNow as Float, s2Amp as Float, s1 as Array<Float>) as Void {
        var last = Storage.getValue("dmL");
        var lastSec = (last instanceof Number) ? last as Number : 0;
        var curDay = Storage.getValue("dmD");
        var storedSum = Storage.getValue("dmS");
        var storedCount = Storage.getValue("dmN");
        var storedFirst = Storage.getValue("dmF");
        var sum = (storedSum instanceof Float) ? storedSum as Float : 0.0;
        var count = (storedCount instanceof Number) ? storedCount as Number : 0;
        var first = (storedFirst instanceof Number) ? storedFirst as Number : 0;
        var tz = System.getClockTime().timeZoneOffset;
        var closed = false;
        // The tide at each whole solar hour, once per pass: the bins are linear
        // between hours anyway, and evaluating them per sample is what a first pass
        // over days of record cannot afford inside the watchdog.
        var tide = new Array<Float>[25];
        for (var h = 0; h < 25; h++) { tide[h] = tidePa(h.toFloat(), s2Amp, s1); }

        for (var i = 0; i < w.size(); i++) {
            if (w[i] <= lastSec) { continue; }
            var day = (w[i] + tz) / 86400;
            if (count > 0 && day != curDay) {
                if (count >= Sager.CAL_MIN_SAMPLES_PER_DAY && (lastSec - first) >= Sager.CAL_MIN_SPAN_SEC) {
                    mDayMeans.add((sum / count.toFloat()).toFloat());
                    mDayNumbers.add(curDay as Number);
                    closed = true;
                }
                sum = 0.0;
                count = 0;
            }
            if (count == 0) {
                curDay = day;
                first = w[i];
            }
            var solarHour = solarHourNow - (nowSec - w[i]).toFloat() / 3600.0;
            solarHour = solarHour - 24.0 * Math.floor(solarHour / 24.0);
            var k = solarHour.toNumber();
            if (k > 23) { k = 23; }
            sum += v[i] - (tide[k] + (solarHour - k.toFloat()) * (tide[k + 1] - tide[k]));
            count += 1;
            lastSec = w[i];
        }

        if (closed) {
            var today = (nowSec + tz) / 86400;
            var keep = 0;
            while (keep < mDayNumbers.size() && mDayNumbers[keep] < today - Sager.CAL_SPREAD_DAYS) { keep += 1; }
            mDayMeans = mDayMeans.slice(keep, null);
            mDayNumbers = mDayNumbers.slice(keep, null);
            Storage.setValue("dmV", mDayMeans);
            Storage.setValue("dmK", mDayNumbers);
        }
        Storage.setValue("dmD", curDay);
        Storage.setValue("dmS", sum);
        Storage.setValue("dmN", count);
        Storage.setValue("dmF", first);
        Storage.setValue("dmL", lastSec);
    }

    hidden function getLongitude() as Float or Null {
        var stored = Storage.getValue("lonDeg");
        return (stored != null) ? (stored as Float) : null;
    }

    // Cached latitude drives both tide harmonics. Refreshed on GPS fix (onPosition).
    hidden function getLatitude() as Float or Null {
        var stored = Storage.getValue("latDeg");
        return (stored != null) ? (stored as Float) : null;
    }

    // Offset from civil clock time to local solar time (hours). The semidiurnal
    // atmospheric tide is phased to solar time, so reading the wrist clock directly
    // costs up to ±1.5 h of phase error inside a timezone, DST included.
    hidden function getSolarShiftHours() as Float {
        var lon = Storage.getValue("lonDeg");
        if (lon == null) { return 0.0; }
        var shift = ((lon as Float) / 15.0) - (System.getClockTime().timeZoneOffset / 3600.0);
        // No timezone sits this far from solar time, so the cached longitude must be
        // stale after travel. A 6 h error would invert the 12 h tide, so use none.
        if (shift > 3.0 || shift < -3.0) { return 0.0; }
        return shift;
    }

    // How long pressure has actually held within a narrow band, read from the sensor
    // record so it means the same thing regardless of how often either app ran.
    // Uses station pressure: a climb blows the band open and reports 0, which is the
    // safe direction.
    hidden function measureSteadyHours(nowSec as Number) as Number {
        if (!((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getPressureHistory))) {
            return 0;
        }
        var it = SensorHistory.getPressureHistory({
            :period => new Time.Duration(STEADY_LOOKBACK_SEC),
            :order => SensorHistory.ORDER_NEWEST_FIRST
        });
        if (it == null) { return 0; }

        var refPa = null;
        var acceptBefore = null;
        var steadySec = 0;
        var guard = 0;
        var s = it.next();
        while (s != null && guard < 400) {
            guard += 1;
            var d = s.data;
            if (d != null) {
                var swhen = s.when.value();
                if (acceptBefore == null || swhen <= (acceptBefore as Number)) {
                    acceptBefore = swhen - STEADY_STEP_SEC;
                    var pa = d as Float;
                    if (refPa == null) { refPa = pa; }
                    var dev = pa - (refPa as Float);
                    if (dev < 0) { dev = -dev; }
                    if (dev > STEADY_BAND_PA) { break; }
                    steadySec = nowSec - swhen;
                }
            }
            s = it.next();
        }

        var hours = steadySec / 3600;
        return (hours > 24) ? 24 : hours;
    }

    // Barometric reduction factor for a given altitude (m): P_msl = P_station / factor.
    // Altitude is clamped to a physically sane band so a glitched elevation sample
    // (sensor encoding errors surface as wild values) can't drive the base term to
    // zero/negative, where Math.pow would return NaN and poison the whole series.
    hidden function mslFactor(altitudeM as Float) as Float {
        var a = altitudeM;
        if (a > 9000.0) { a = 9000.0; }
        else if (a < -500.0) { a = -500.0; }
        return Math.pow(1.0 - (0.0065 * a / 288.15), 5.255);
    }

    // Load elevation history into parallel [whenSec[], altM[]] anchors, newest-first,
    // decimated to ALT_ANCHOR_SEC and rebuilt from the present backwards through a
    // slew-rate gate, so only movement too fast to be weather counts as real altitude.
    // Returns null when no elevation history is available (callers then use raw
    // station pressure, i.e. behave exactly as before - safe at constant altitude).
    hidden function loadElevationSeries() as Array or Null {
        if (!((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getElevationHistory))) {
            return null;
        }
        var it = SensorHistory.getElevationHistory({:order => SensorHistory.ORDER_NEWEST_FIRST});
        if (it == null) { return null; }
        var whenArr = new Array<Number>[0];
        var altArr = new Array<Float>[0];
        var s = it.next();
        var guard = 0;
        var acceptBefore = null;
        var prevRaw = null;
        var prevWhen = 0;
        var gated = 0.0;
        while (s != null && guard < 600) {
            guard += 1;
            if (s.data != null) {
                var swhen = s.when.value();
                if (acceptBefore == null || swhen <= (acceptBefore as Number)) {
                    acceptBefore = swhen - ALT_ANCHOR_SEC;
                    var raw = s.data as Float;
                    if (prevRaw == null) {
                        gated = raw;
                    } else {
                        var dtH = (prevWhen - swhen) / 3600.0;
                        var dAlt = raw - (prevRaw as Float);
                        var mag = (dAlt < 0) ? -dAlt : dAlt;
                        if (dtH > 0.0 && mag > ALT_SLEW_M_PER_H * dtH) {
                            gated += dAlt;
                        }
                    }
                    prevRaw = raw;
                    prevWhen = swhen;
                    whenArr.add(swhen);
                    altArr.add(gated);
                }
            }
            s = it.next();
        }
        if (whenArr.size() == 0) { return null; }
        return [whenArr, altArr];
    }

    // Gated altitude at a timestamp, linearly interpolated between anchors. Holding
    // the nearest anchor instead would misplace a 400 m/h ascent by up to 33 m (4 hPa).
    hidden function altAtAnchor(ez as Array<Number>, ea as Array<Float>, idx as Number, whenSec as Number) as Float {
        var altM = ea[idx];
        if (idx > 0 && ez[idx - 1] > whenSec) {
            var span = (ez[idx - 1] - ez[idx]).toFloat();
            if (span > 0.0) {
                altM = altM + (ea[idx - 1] - altM) * ((whenSec - ez[idx]).toFloat() / span);
            }
        }
        return altM;
    }

    // Atmospheric tide at a local solar hour (Pa). Shared with the watch face so the
    // two apps cannot disagree on the correction; see the Sager module.
    //
    // The measured bins are used wherever they are covered enough to answer.
    // Collapsing them onto a single sinusoid, which is what the profile returns,
    // discards the shape that made measuring them worthwhile: at the reference
    // station the fitted wave leaves 22.6 Pa RMS against 6.9 Pa for the bins.
    hidden function tidePa(solarHour as Float, s2Amp as Float, s1 as Array<Float>) as Float {
        if (mCycleBins != null) {
            var measured = Sager.binTidePa(solarHour, s2Amp,
                                           mCycleBins as Array<Float>, mCycleMask);
            if (measured != null) { return measured as Float; }
        }
        return Sager.tidePa(solarHour, s2Amp, s1[0], s1[1]);
    }

    // Tide-corrected pressure change over the last `hours`, from a short-window linear
    // fit. Returns null when the window is too thin, has no time spread, or when the
    // data does not actually reach back far enough to be worth extrapolating.
    hidden function shortWindowDiff(n as Number, sx as Float, sy as Float, sxy as Float,
                                    sx2 as Float, spanH as Float, hours as Float,
                                    hourNow as Float, s2Amp as Float, s1 as Array<Float>) as Float or Null {
        if (n < 3) { return null; }
        if (spanH < hours * SHORT_WINDOW_MIN_COVERAGE) { return null; }
        var nf = n.toFloat();
        var denom = nf * sx2 - sx * sx;
        if (denom <= 0.001) { return null; }
        var slopeAge = (nf * sxy - sx * sy) / denom;
        return (-hours * slopeAge) - (tidePa(hourNow, s2Amp, s1) - tidePa(hourNow - hours, s2Amp, s1));
    }

    // Reduce a single station-pressure sample to MSL using the most-recent
    // elevation at or before its timestamp (zero-order hold). Returns the raw
    // value unchanged when no elevation series is available.
    hidden function mslReduce(stationPa as Float, whenSec as Number, elevWhen as Array<Number> or Null, elevAlt as Array<Float> or Null) as Float {
        if (elevWhen == null || elevAlt == null) { return stationPa; }
        var ez = elevWhen as Array<Number>;
        var ea = elevAlt as Array<Float>;
        if (ez.size() == 0) { return stationPa; }
        var idx = 0;
        while (idx < ez.size() - 1 && ez[idx] > whenSec) { idx += 1; }
        return stationPa / mslFactor(altAtAnchor(ez, ea, idx, whenSec));
    }

    function getTemperatureIterator() as SensorHistory.SensorHistoryIterator or Null {
        // Check device for SensorHistory compatibility
        if ((Toybox has :SensorHistory) && (Toybox.SensorHistory has :getTemperatureHistory)) {
            return SensorHistory.getTemperatureHistory({:order => SensorHistory.ORDER_NEWEST_FIRST});
        }

        return null;
    }

    function getTemperature(sensorInfo as Sensor.Info or Null) as String {
        var temperature = null;
        var bias = 0.0;

        var temperatureIter = getTemperatureIterator();

        if (temperatureIter != null) {
            var histTemp = temperatureIter.next();
            if (histTemp != null && histTemp.data != null) {
                temperature = histTemp.data;
            }
        }

        var worn = sensorInfo != null && sensorInfo has :onBody && sensorInfo.onBody != null ? sensorInfo.onBody : true;

        if (temperature != null) {
            if (worn) {
                // Use heart rate as activity proxy for body-heat bias.
                // Higher HR → more blood flow → warmer skin → larger offset.
                var hr = (sensorInfo != null && sensorInfo has :heartRate && sensorInfo.heartRate != null) ? sensorInfo.heartRate : 0;
                if (hr > 130)      { mWornBias = 9.0; }
                else if (hr > 100) { mWornBias = 7.5; }
                else if (hr > 70)  { mWornBias = 6.0; }
                else if (hr > 0)   { mWornBias = 5.0; }
                else               { mWornBias = 6.0; }
                mUnwornSinceMs = -1;
                bias = mWornBias;
            } else {
                // Decay the last bias rather than dropping it, otherwise taking the
                // watch off steps the displayed temperature by several degrees.
                if (mUnwornSinceMs < 0) { mUnwornSinceMs = System.getTimer(); }
                var elapsed = (System.getTimer() - mUnwornSinceMs).toFloat();
                bias = mWornBias * Math.pow(0.5, elapsed / BIAS_HALF_LIFE_MS);
            }
        }

        if (temperature != null) {
            temperature = Math.round(temperature - bias);
            if (mNotMetricTemp) {
                temperature = Math.round(temperature * 9.0 / 5.0 + 32);
            }
            return temperature.format("%.0f") + (mNotMetricTemp ? "°F" : "°C");
        }

        return "";
    }

    function myMod(a as Numeric, b as Numeric) as Numeric {
        var d = (b < 0) ? -b : b;
        var m = (a - ((a / d).toLong() * d));
        var r = ((m < 0) ? (d + m) : m);
        
        return ((b < 0) ? (r + b) : r);
    }

    function drawCompass(dc as Dc, heading as Float) as Void {
        var w = dc.getWidth();
        var h = dc.getHeight();
        var centerX = w / 2;
        var centerY = h / 2;
        var layouts = mScreenLayout;
        if (layouts == null) {
            layouts = getLayout(h);
        }
        var radius = ((w < h) ? centerX : centerY) - layouts[5];

        var font = Graphics.FONT_SYSTEM_XTINY;
        var textHeight = (mCompassTextHeight >= 0) ? mCompassTextHeight : dc.getFontHeight(font);

        // Tick radii
        var tickOuter = radius - textHeight + 5;
        var tickInnerMajor = tickOuter - 8;
        var tickInnerMinor = tickOuter - 4;
        var headingRad = Math.toRadians(heading);
        var sinH = Math.sin(headingRad);
        var cosH = Math.cos(headingRad);

        var tickSin = mTickSin as Array<Float>;
        var tickCos = mTickCos as Array<Float>;
        var labelSin = mLabelSin as Array<Float>;
        var labelCos = mLabelCos as Array<Float>;

        // Minor ticks - single state setup, then batch all 12
        dc.setPenWidth(1);
        dc.setColor(0x888888, Graphics.COLOR_TRANSPARENT);
        for (var i = 0; i < 16; i++) {
            if (i % 4 == 0) { continue; }
            var sinA = (tickSin[i] * cosH) - (tickCos[i] * sinH);
            var cosA = (tickCos[i] * cosH) + (tickSin[i] * sinH);
            dc.drawLine(
                centerX + tickInnerMinor * sinA, centerY - tickInnerMinor * cosA,
                centerX + tickOuter * sinA, centerY - tickOuter * cosA
            );
        }
        // Major ticks - single state setup, then batch all 4
        dc.setPenWidth(2);
        dc.setColor(Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
        for (var i = 0; i < 16; i += 4) {
            var sinA = (tickSin[i] * cosH) - (tickCos[i] * sinH);
            var cosA = (tickCos[i] * cosH) + (tickSin[i] * sinH);
            dc.drawLine(
                centerX + tickInnerMajor * sinA, centerY - tickInnerMajor * cosA,
                centerX + tickOuter * sinA, centerY - tickOuter * cosA
            );
        }

        // Draw 8 cardinal labels
        for (var j = 0; j < mCompassLabels.size(); j++) {
            var baseLabelSin = labelSin[j];
            var baseLabelCos = labelCos[j];
            var sinB = (baseLabelSin * cosH) - (baseLabelCos * sinH);
            var cosB = (baseLabelCos * cosH) + (baseLabelSin * sinH);

            var x = centerX + radius * sinB;
            var y = centerY - radius * cosB - (textHeight / 2);

            dc.setColor((j == 0) ? Graphics.COLOR_RED : Graphics.COLOR_WHITE, Graphics.COLOR_TRANSPARENT);
            dc.drawText(x, y, font, mCompassLabels[j], Graphics.TEXT_JUSTIFY_CENTER);
        }

        // Draw static arrow
        dc.drawBitmap(centerX - arrowBitmap.getWidth() / 2, centerY - radius, arrowBitmap);
    }
}

(:glance)
class SimplyWeatherGlanceView extends WatchUi.GlanceView {
    var titleY as Number = 30;
    var valueY as Number = 60;
    var mFallbackTitle as String = "";
    var mTitleCache as String = "";
    var mCachedMonth as Number = 1;
    var mCachedHour as Number = -1;
    var mCachedMinute as Number = -1;

    var mIconClearDay;
    var mIconClearNight;
    var mIconCloudDay;
    var mIconCloudNight;
    var mIconSnowDay;
    var mIconSnowNight;
    var mIconRainDay;
    var mIconRainNight;
    var mIconSnow;
    var mIconRain;
    var mIconSnowStorm;
    var mIconThunderStorm;

    function initialize() {
        GlanceView.initialize();

        mFallbackTitle = WatchUi.loadResource(Rez.Strings.AppName) as String;
        refreshTitle();

        mIconClearDay = WatchUi.loadResource(Rez.Drawables.ClearDay);
        mIconClearNight = WatchUi.loadResource(Rez.Drawables.ClearNight);
        mIconCloudDay = WatchUi.loadResource(Rez.Drawables.CloudDay);
        mIconCloudNight = WatchUi.loadResource(Rez.Drawables.CloudNight);
        mIconSnowDay = WatchUi.loadResource(Rez.Drawables.SnowDay);
        mIconSnowNight = WatchUi.loadResource(Rez.Drawables.SnowNight);
        mIconRainDay = WatchUi.loadResource(Rez.Drawables.RainDay);
        mIconRainNight = WatchUi.loadResource(Rez.Drawables.RainNight);
        mIconSnow = WatchUi.loadResource(Rez.Drawables.Snow);
        mIconRain = WatchUi.loadResource(Rez.Drawables.Rain);
        mIconSnowStorm = WatchUi.loadResource(Rez.Drawables.SnowStorm);
        mIconThunderStorm = WatchUi.loadResource(Rez.Drawables.ThunderStorm);
    }

    function refreshTitle() as Void {
        var AppTitle = Properties.getValue("AppTitle");
        mTitleCache = (AppTitle != null) ? (AppTitle as String) : mFallbackTitle;
    }

    function getTitle() as String {
        if (mTitleCache == "") {
            refreshTitle();
        }

        return mTitleCache;
    }

    function refreshMonthCache(hour as Number, minute as Number) as Void {
        if (hour == mCachedHour && minute == mCachedMinute) {
            return;
        }

        var today = Gregorian.info(Time.now(), Time.FORMAT_SHORT);
        mCachedMonth = today.month;
        mCachedHour = hour;
        mCachedMinute = minute;
    }

    function onLayout(dc as Dc) as Void {
        var dHeight = dc.getHeight();
        var tHeight = dc.getFontHeight(Graphics.FONT_GLANCE);
        var vHeight = dc.getFontHeight(Graphics.FONT_GLANCE);
        
        titleY = (dHeight - tHeight - vHeight) / 2;
        
        if ((tHeight + vHeight) > dHeight) {
            titleY -= 2;
        }
        
        valueY = titleY + tHeight;
    }

    function getWeatherIcon(forecastNumber as Number, isDaytime as Boolean, winter as Boolean) {
        if (forecastNumber <= 1) {
            return isDaytime ? mIconClearDay : mIconClearNight;
        } else if (forecastNumber <= 6) {
            return isDaytime ? mIconCloudDay : mIconCloudNight;
        } else if (forecastNumber <= 14) {
            return winter ? (isDaytime ? mIconSnowDay : mIconSnowNight) : (isDaytime ? mIconRainDay : mIconRainNight);
        } else if (forecastNumber <= 21) {
            return winter ? mIconSnow : mIconRain;
        }

        return winter ? mIconSnowStorm : mIconThunderStorm;
    }

    function onUpdate(dc as Dc) as Void {
        dc.setColor(Graphics.COLOR_BLACK,Graphics.COLOR_BLACK);
        dc.clear();
        dc.setColor(Graphics.COLOR_WHITE,Graphics.COLOR_TRANSPARENT);

        var fc = Storage.getValue("forecast");
        if (fc == null) { fc = ""; }

        dc.setColor(Graphics.COLOR_WHITE,Graphics.COLOR_BLACK);
        dc.drawText(0, valueY, Graphics.FONT_GLANCE, fc, Graphics.TEXT_JUSTIFY_LEFT); // tiny font

        var AppTitle = getTitle();
        var fnt = Graphics.FONT_GLANCE;

        dc.setColor(Graphics.COLOR_WHITE,Graphics.COLOR_BLACK);
        dc.drawText(0, titleY, fnt, AppTitle, Graphics.TEXT_JUSTIFY_LEFT);

        // Weather icons
        var forecastNumber = Storage.getValue("forecastNumber");
        if (forecastNumber == null) { forecastNumber = 0; }
        var clockTime = System.getClockTime();
        var hour = clockTime.hour;
        refreshMonthCache(hour, clockTime.min);
        var isDaytime = (hour >= 7 && hour < 19);

        var hemisphere = Storage.getValue("hemisphere");
        if (!(hemisphere instanceof Number)) { hemisphere = 1; } // fallback to northern

        var winter = (hemisphere == 1)
                                        ? (mCachedMonth == 12 || mCachedMonth <= 2)   // Northern hemisphere: Dec-Feb
                                        : (mCachedMonth >= 6 && mCachedMonth <= 8);   // Southern hemisphere: Jun-Aug

        var weatherIcon = getWeatherIcon(forecastNumber, isDaytime, winter);

        var xWeatherIcon = dc.getWidth() - weatherIcon.getWidth() - 10;
        var yWeatherIcon = valueY - 25;

        dc.drawBitmap(xWeatherIcon, yWeatherIcon, weatherIcon);
    }

}
