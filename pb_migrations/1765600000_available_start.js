/// <reference path="../pb_data/types.d.ts" />

// budgets.available_start   the month where someone told the app what was in the bank, so
//                           "Available" (money outside the envelopes) is counted from a real
//                           figure. Until a month has it (or a correction), the app asks for the
//                           bank figure instead of showing a total that started from $0.
//                           Set by POST /api/fills with "start": true.

migrate(
  (app) => {
    const budgets = app.findCollectionByNameOrId("budgets");
    budgets.fields.add(new BoolField({ name: "available_start" }));
    app.save(budgets);
  },
  (app) => {
    const budgets = app.findCollectionByNameOrId("budgets");
    budgets.fields.removeByName("available_start");
    app.save(budgets);
  },
);
