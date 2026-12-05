// ops.slop's Decimal lines with Java's BigDecimal, item for item, for run.sh to put beside them. Equality and Set.has go by value, as Sloppy's do:
// compareTo, and a HashSet of stripTrailingZeros, since BigDecimal's own equals and hashCode count the scale.
//
//     java benchmarks/decimal/DecimalBench.java [ROUNDS]
import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.HashSet;
import java.util.function.LongSupplier;

public class DecimalBench {
    static long sink;

    static void timed(String name, int rounds, int count, LongSupplier work) {
        double best = Double.MAX_VALUE;
        for (int r = 0; r < rounds; r++) {
            long start = System.nanoTime();
            sink += work.getAsLong();
            double took = (double) (System.nanoTime() - start) / count;
            if (took < best) best = took;
        }
        System.out.println(name + "\t" + best);
    }

    static BigDecimal lineTotal(BigDecimal total, BigDecimal price, BigDecimal qty) {
        return total.add(price.multiply(qty));
    }

    public static void main(String[] args) {
        int rounds = args.length > 0 ? Integer.parseInt(args[0]) : 5;
        int n = 1000000;
        BigDecimal[] ps = new BigDecimal[n], rs = new BigDecimal[n], fs4 = new BigDecimal[n], qs = new BigDecimal[n], bs = new BigDecimal[n], ws = new BigDecimal[n];
        long[] qi = new long[n];
        String[] ts = new String[n];
        BigDecimal nearly = new BigDecimal("9999999999999999999999999999.000000");
        BigDecimal wide = new BigDecimal("1234567890123456789012345678901234567.89");
        for (int i = 0; i < n; i++) {
            int c = i % 100000 + 1;
            ps[i] = BigDecimal.valueOf(c, 2);
            rs[i] = BigDecimal.valueOf(i % 1000 + 1, 3);
            fs4[i] = BigDecimal.valueOf(c * 7L + 3, 4);
            qs[i] = BigDecimal.valueOf(i % 7 + 1);
            qi[i] = i % 7 + 1;
            ts[i] = ps[i].add(BigDecimal.valueOf(12000)).toPlainString();
            bs[i] = nearly.add(BigDecimal.valueOf(i, 6));
            ws[i] = wide.add(ps[i]);
        }
        BigDecimal half = new BigDecimal("500.00");
        BigDecimal zero2 = new BigDecimal("0.00"), zero3 = new BigDecimal("0.000");
        timed("add", rounds, n, () -> { BigDecimal t = zero2; for (int i = 0; i < n; i++) t = t.add(ps[i]); return t.longValue(); });
        timed("add, scales 3 and 2", rounds, n, () -> { BigDecimal t = zero3; for (int i = 0; i < n; i++) t = t.add(ps[i]); return t.longValue(); });
        timed("subtract", rounds, n, () -> { BigDecimal t = zero2; for (int i = 0; i < n; i++) t = t.subtract(ps[i]); return t.longValue(); });
        timed("multiply-add", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < n; i++) t = t.add(ps[i].multiply(qs[i])); return t.longValue(); });
        timed("multiply-add by an int", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < n; i++) t = t.add(ps[i].multiply(BigDecimal.valueOf(qi[i]))); return t.longValue(); });
        timed("multiply-add, through a call", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < n; i++) t = lineTotal(t, ps[i], qs[i]); return t.longValue(); });
        timed("multiply, scales 2 and 3", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < n; i++) t = t.add(ps[i].multiply(rs[i])); return t.longValue(); });
        timed("compare", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) if (ps[i].compareTo(half) < 0) k++; return k; });
        timed("compare, scales 2 and 3", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) if (ps[i].compareTo(rs[i]) < 0) k++; return k; });
        timed("==", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) if (ps[i].compareTo(ps[n - 1 - i]) == 0) k++; return k; });
        timed("==, scales 2 and 3", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) if (ps[i].compareTo(rs[i]) == 0) k++; return k; });
        HashSet<BigDecimal> some = new HashSet<>();
        for (int i = 0; i < 1000; i++) some.add(ps[i * 37].stripTrailingZeros());
        timed("Set.has", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) if (some.contains(ps[i].stripTrailingZeros())) k++; return k; });
        timed("parse", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) k += new BigDecimal(ts[i]).scale(); return k; });
        timed("toString", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) k += ps[i].toPlainString().length(); return k; });
        timed("interpolated", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) k += (ps[i].toPlainString() + " NOK").length(); return k; });
        timed("round to 2 places", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < n; i++) t = t.add(fs4[i].setScale(2, RoundingMode.HALF_EVEN)); return t.longValue(); });
        timed("divide by an int", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < n; i++) t = t.add(ps[i].divide(BigDecimal.valueOf(qi[i]), 2, RoundingMode.HALF_EVEN)); return t.longValue(); });
        timed("divide", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < n; i++) t = t.add(ps[i].divide(rs[i], 4, RoundingMode.HALF_EVEN)); return t.longValue(); });
        timed("sum", rounds, n, () -> { BigDecimal t = BigDecimal.ZERO; for (BigDecimal p : ps) t = t.add(p); return t.longValue(); });
        timed("add to 35 digits", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) k += bs[i].add(bs[i]).signum(); return k; });
        timed("add, 39 digits and 5", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) k += ws[i].add(ps[i]).signum(); return k; });
        timed("multiply, 39 digits by 1", rounds, n, () -> { long k = 0; for (int i = 0; i < n; i++) k += ws[i].multiply(qs[i]).signum(); return k; });
        int m = 200000;
        BigDecimal base = new BigDecimal("1234567890123456789012345678901234567890.1234567890");
        BigDecimal[] big = new BigDecimal[m];
        for (int i = 0; i < m; i++) big[i] = base.add(BigDecimal.valueOf(i));
        timed("multiply-add at 50 digits", rounds, m, () -> { BigDecimal t = BigDecimal.ZERO; for (int i = 0; i < m; i++) t = lineTotal(t, big[i], qs[i]); return t.signum(); });
        if (sink == 7171717171L) System.out.println();
    }
}
