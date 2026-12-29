/* Microsoft's headers define these inline, so the libraries do not have them. */
double fabs(double), floor(double), ceil(double);
float fabsf(float x) { return (float)fabs(x); }
long double fabsl(long double x) { return fabs((double)x); }
long double floorl(long double x) { return floor((double)x); }
long double ceill(long double x) { return ceil((double)x); }
