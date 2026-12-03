// P124 (Windows ARM64): C++ exceptions through arm64_win frames.
extern "C" long long p124_pressure(long long a, long long b, long long cb);

extern "C" long long
p124_thrower(long long b)
{
	if (b == 77)
		throw 4242LL;
	return 2 * b;
}

extern "C" long long
p124_cxx_catch(long long a, long long b, long long c)
{
	(void)c;
	try {
		return p124_pressure(a, b, (long long)(&p124_thrower));
	} catch (long long v) {
		return v + a;
	}
}
