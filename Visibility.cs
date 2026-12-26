// Jellyfish visibility geometry. Kept to C# 5 so Windows PowerShell 5.1 can compile it.
using System;
using System.Collections.Generic;
using System.Linq;

public class SkyPoint
{
    public int T;          // seconds after liftoff
    public double Az;      // compass bearing from the viewer
    public double El;      // degrees above the horizon
    public bool Lit;       // plume in direct sunlight
    public double Value;   // 0..1 visibility at this moment
}

public class SkyResult
{
    public double Score;        // 0..1, before clouds
    public double SunElevation; // viewer's sun elevation at liftoff + 4 min
    public double MaxElevation; // highest the plume gets
    public bool AnyLit;
    public int BestT, StartT, EndT;
    public double BestAz, BestEl;
    public List<SkyPoint> Path = new List<SkyPoint>();
}

public static class Jelly
{
    const double R = 6371.0, D2R = Math.PI / 180, R2D = 180 / Math.PI;

    // Typical Falcon 9 ascent to low orbit: seconds, altitude km, downrange km.
    static readonly double[] TT = { 0, 60, 90, 120, 150, 180, 240, 300, 360, 420, 480, 530 };
    static readonly double[] AL = { 0, 8, 20, 42, 68, 90, 120, 138, 148, 153, 156, 158 };
    static readonly double[] DR = { 0, 3, 14, 40, 80, 145, 330, 560, 830, 1120, 1430, 1700 };

    static double Interp(double[] ys, double t)
    {
        for (int i = 1; i < TT.Length; i++)
            if (t <= TT[i]) return ys[i - 1] + (ys[i] - ys[i - 1]) * (t - TT[i - 1]) / (TT[i] - TT[i - 1]);
        return ys[ys.Length - 1];
    }

    static double Clamp01(double x) { return Math.Max(0, Math.Min(1, x)); }

    public static double SunElevation(double lat, double lon, DateTime utc)
    {
        double d = (utc - new DateTime(2000, 1, 1, 12, 0, 0, DateTimeKind.Utc)).TotalDays;
        double g = (357.529 + 0.98560028 * d) * D2R;
        double q = 280.459 + 0.98564736 * d;
        double L = (q + 1.915 * Math.Sin(g) + 0.020 * Math.Sin(2 * g)) * D2R;
        double e = (23.439 - 0.00000036 * d) * D2R;
        double ra = Math.Atan2(Math.Cos(e) * Math.Sin(L), Math.Cos(L));
        double dec = Math.Asin(Math.Sin(e) * Math.Sin(L));
        double gmst = (280.46061837 + 360.98564736629 * d) * D2R;
        double ha = gmst + lon * D2R - ra;
        return Math.Asin(Math.Sin(lat * D2R) * Math.Sin(dec) + Math.Cos(lat * D2R) * Math.Cos(dec) * Math.Cos(ha)) * R2D;
    }

    public static double[] Destination(double lat, double lon, double bearing, double km)
    {
        double a = km / R, b = bearing * D2R, p = lat * D2R;
        double p2 = Math.Asin(Math.Sin(p) * Math.Cos(a) + Math.Cos(p) * Math.Sin(a) * Math.Cos(b));
        double l2 = lon * D2R + Math.Atan2(Math.Sin(b) * Math.Sin(a) * Math.Cos(p), Math.Cos(a) - Math.Sin(p) * Math.Sin(p2));
        return new double[] { p2 * R2D, l2 * R2D };
    }

    public static double DistanceKm(double lat1, double lon1, double lat2, double lon2)
    {
        double a = Math.Pow(Math.Sin((lat2 - lat1) * D2R / 2), 2)
                 + Math.Cos(lat1 * D2R) * Math.Cos(lat2 * D2R) * Math.Pow(Math.Sin((lon2 - lon1) * D2R / 2), 2);
        return 2 * R * Math.Asin(Math.Sqrt(a));
    }

    static double Bearing(double lat1, double lon1, double lat2, double lon2)
    {
        double dl = (lon2 - lon1) * D2R, a = lat1 * D2R, b = lat2 * D2R;
        double x = Math.Atan2(Math.Sin(dl) * Math.Cos(b), Math.Cos(a) * Math.Sin(b) - Math.Sin(a) * Math.Cos(b) * Math.Cos(dl)) * R2D;
        return (x + 360) % 360;
    }

    public static SkyResult Evaluate(double lat, double lon, double padLat, double padLon, double launchAz, DateTime netUtc)
    {
        SkyResult r = new SkyResult();
        r.MaxElevation = -90;
        r.SunElevation = SunElevation(lat, lon, netUtc.AddSeconds(240));
        for (int t = 130; t <= 530; t += 10)
        {
            double alt = Interp(AL, t);
            // The expanding plume reaches above the rocket itself.
            double h = alt + Math.Min(25, Math.Max(0, (alt - 60) * 0.6));
            double[] p = Destination(padLat, padLon, launchAz, Interp(DR, t));
            double c = DistanceKm(lat, lon, p[0], p[1]) / R;
            double el = Math.Atan2(Math.Cos(c) - R / (R + h), Math.Sin(c)) * R2D;
            DateTime when = netUtc.AddSeconds(t);
            // Lowest 15 km of atmosphere blocks most of the grazing sunlight.
            double dip = Math.Acos(Math.Min(1, (R + 15) / (R + h))) * R2D;
            bool lit = SunElevation(p[0], p[1], when) > -dip;
            double dark = Clamp01((-SunElevation(lat, lon, when) - 4) / 4);
            double high = Clamp01((el - 1) / 6);
            SkyPoint s = new SkyPoint();
            s.T = t; s.El = el; s.Az = Bearing(lat, lon, p[0], p[1]); s.Lit = lit;
            s.Value = lit ? dark * high : 0;
            r.Path.Add(s);
            r.MaxElevation = Math.Max(r.MaxElevation, el);
            if (lit && el > 1) r.AnyLit = true;
        }
        // Average of the best two minutes: brief glimpses score low.
        r.Score = r.Path.Select(x => x.Value).OrderByDescending(x => x).Take(12).Sum() / 12;
        List<SkyPoint> seen = r.Path.Where(x => x.Value > 0.1).ToList();
        SkyPoint best = seen.Count > 0 ? seen.OrderByDescending(x => x.Value * 100 + x.El).First()
                                       : r.Path.OrderByDescending(x => x.El).First();
        r.BestT = best.T; r.BestAz = best.Az; r.BestEl = best.El;
        r.StartT = seen.Count > 0 ? seen.First().T : best.T;
        r.EndT = seen.Count > 0 ? seen.Last().T : best.T;
        return r;
    }
}
