# Parameter flow, rejected

Moving an `own` parameter without putting a value back leaves the next loop pass without a value to move. The diagnostic points at the move and says how to restore the parameter or leave the loop.
