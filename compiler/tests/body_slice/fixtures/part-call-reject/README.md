# Part transfers refused at calls

A part passed without `own` gets an edit. A read after the take fails, including a read in the next operand before the call runs. A direct overlap wins over a missing marker. A nested argument's take can end an earlier argument's borrow, even when the take lacks `own`: adding the marker alone would not fix that call. The receipt compares the ordered diagnostics and rejects changed advice or a deleted edit.
