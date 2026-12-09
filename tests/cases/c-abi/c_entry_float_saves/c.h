// C that holds eight doubles across a call to a Kova function it is given.
typedef double (*churn_fn)(double);
double keep_across(churn_fn f, double seed);
