# Optional and enum match refusals

Even when only one variant's arm falls through or breaks an enclosing loop, reading its field outside that arm needs a new match. A multi-pattern arm gives no variant proof either. Compare the field refusal after the competing null-pattern diagnostic and its removal edit. On a nested optional, the subject diagnostic comes before checking patterns and explains how to test the outer null first.
