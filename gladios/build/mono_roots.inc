/* Included in the bundled Unity Mono Boehm adapter. No allocation or locks
 * during marking. Group adjacent live slots into ranges, including fragments
 * used for frame data, without scanning unwound frames or empty capacity. */
static void (*interp_mark) (gpointer, GcScanFunc, gpointer, gboolean);

typedef struct {
	gpointer *first;
	gpointer *past;
} InterpRoots;

static void
mark_interp_slot (gpointer *slot, gpointer user_data)
{
	InterpRoots *range = (InterpRoots *)user_data;
	if (slot != range->past) {
		if (range->first)
			GC_push_all_eager (range->first, range->past);
		range->first = slot;
	}
	range->past = slot + 1;
}

static void
push_interpreter_roots (MonoThreadInfo *info)
{
	if (interp_mark) {
		InterpRoots range = { NULL, NULL };
		interp_mark (info, mark_interp_slot, &range, FALSE);
		if (range.first)
			GC_push_all_eager (range.first, range.past);
	}
}
