// C that calls the Kova function it is given, `times` times.
typedef double (*churn_fn)(double);
static inline double through(churn_fn f, double x, int times) {
    double sum = 0;
    for (int i = 0; i < times; i++) sum += f(x + i);
    return sum;
}

static double twice(double x) { return 2 * x; }

// Whether `f(x)` is `wanted` and gives back the bits d8–d15 held.
int kept_by(churn_fn f, double x, double wanted);
// The same of the export `waits_and_churns`, called by name here and on threads C starts.
int kept_by_export(double wanted);
