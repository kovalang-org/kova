int increment(int value);
int finish(int value);

int compute(int value) { return finish(increment(value)); }
