void remember_thread(int stamp);
double wait_for_peer(int stamp, double value, double (*check)(double));
void release_peer(void);
