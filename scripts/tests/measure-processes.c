// SPDX-License-Identifier: Apache-2.0
// Optional observer in the target test's private PID namespace. Count each
// process once, excluding this observer. Sum PSS before taking the maximum.
#include <dirent.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

static unsigned long pss(int pid)
{
	char buf[128];
	unsigned long value = 0;
	snprintf(buf, sizeof(buf), "/proc/%d/smaps_rollup", pid);
	FILE *file = fopen(buf, "r");
	if (!file)
		return 0; // A short-lived process can disappear between reads.
	while (fgets(buf, sizeof(buf), file))
		if (sscanf(buf, "Pss: %lu", &value) == 1)
			break;
	fclose(file);
	return value;
}

int main(void)
{
	int self = getpid(), peak = 0, samples = 0;
	unsigned long max_pss = 0;
	struct stat state;
	if (getppid() != 1 || !pss(self))
		return 1;
	DIR *proc = opendir("/proc");
	if (!proc)
		return 1;
	for (;;) {
		if (stat("/tmp/profile-active", &state))
			return 1;
		if (!state.st_size)
			break;
		int count = 0;
		unsigned long total = 0;
		struct dirent *entry;
		rewinddir(proc);
		while ((entry = readdir(proc))) {
			int pid = atoi(entry->d_name);
			if (pid > 0 && pid != self) {
				unsigned long kb = pss(pid);
				if (kb) {
					count++;
					total += kb;
				}
			}
		}
		if (count > peak)
			peak = count;
		if (total > max_pss)
			max_pss = total;
		samples++;
		usleep(250);
	}
	closedir(proc);
	printf("processes=%d pssKiB=%lu samples=%d\n", peak, max_pss, samples);
	return peak > 0 ? 0 : 1;
}
