//! Zig's safety checks (bounds, overflow, unreachable, ...) all funnel into
//! one kernel function, with no formatting and no allocation on the way.

pub fn Panic(comptime handler: fn ([]const u8, ?usize) noreturn) type {
    return struct {
        pub const call_fn = handler;

        pub fn call(msg: []const u8, ra: ?usize) noreturn {
            @branchHint(.cold);
            call_fn(msg, ra orelse @returnAddress());
        }

        pub fn sentinelMismatch(expected: anytype, found: @TypeOf(expected)) noreturn {
            _ = found;
            call_fn("sentinel mismatch", @returnAddress());
        }

        pub fn unwrapError(err: anyerror) noreturn {
            call_fn(@errorName(err), @returnAddress());
        }

        pub fn outOfBounds(index: usize, len: usize) noreturn {
            _ = index;
            _ = len;
            call_fn("index out of bounds", @returnAddress());
        }

        pub fn startGreaterThanEnd(start: usize, end: usize) noreturn {
            _ = start;
            _ = end;
            call_fn("start index is larger than end index", @returnAddress());
        }

        pub fn inactiveUnionField(active: anytype, accessed: @TypeOf(active)) noreturn {
            _ = accessed;
            call_fn("access of inactive union field", @returnAddress());
        }

        pub fn sliceCastLenRemainder(src_len: usize) noreturn {
            _ = src_len;
            call_fn("slice length does not divide exactly into destination elements", @returnAddress());
        }

        pub fn reachedUnreachable() noreturn {
            call_fn("reached unreachable code", @returnAddress());
        }

        pub fn unwrapNull() noreturn {
            call_fn("attempt to use null value", @returnAddress());
        }

        pub fn castToNull() noreturn {
            call_fn("cast causes pointer to be null", @returnAddress());
        }

        pub fn incorrectAlignment() noreturn {
            call_fn("incorrect alignment", @returnAddress());
        }

        pub fn invalidErrorCode() noreturn {
            call_fn("invalid error code", @returnAddress());
        }

        pub fn unexpectedErrorCode(err: anyerror) noreturn {
            call_fn(@errorName(err), @returnAddress());
        }

        pub fn integerOutOfBounds() noreturn {
            call_fn("integer does not fit in destination type", @returnAddress());
        }

        pub fn integerOverflow() noreturn {
            call_fn("integer overflow", @returnAddress());
        }

        pub fn shlOverflow() noreturn {
            call_fn("left shift overflowed bits", @returnAddress());
        }

        pub fn shrOverflow() noreturn {
            call_fn("right shift overflowed bits", @returnAddress());
        }

        pub fn divideByZero() noreturn {
            call_fn("division by zero", @returnAddress());
        }

        pub fn exactDivisionRemainder() noreturn {
            call_fn("exact division produced remainder", @returnAddress());
        }

        pub fn integerPartOutOfBounds() noreturn {
            call_fn("integer part of floating point value out of bounds", @returnAddress());
        }

        pub fn corruptSwitch() noreturn {
            call_fn("switch on corrupt value", @returnAddress());
        }

        pub fn shiftRhsTooBig() noreturn {
            call_fn("shift amount is greater than the type size", @returnAddress());
        }

        pub fn invalidEnumValue() noreturn {
            call_fn("invalid enum value", @returnAddress());
        }

        pub fn forLenMismatch() noreturn {
            call_fn("for loop over objects with non-equal lengths", @returnAddress());
        }

        pub fn copyLenMismatch() noreturn {
            call_fn("source and destination have non-equal lengths", @returnAddress());
        }

        pub fn memcpyAlias() noreturn {
            call_fn("@memcpy arguments alias", @returnAddress());
        }

        pub fn noreturnReturned() noreturn {
            call_fn("'noreturn' function returned", @returnAddress());
        }

        pub fn loadUninstantiableType() noreturn {
            call_fn("load of uninstantiable type", @returnAddress());
        }
    };
}
