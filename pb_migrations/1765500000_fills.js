/// <reference path="../pb_data/types.d.ts" />

// Filling envelopes, the way Goodbudget does it.
//
// fills                     one "Fill Envelopes" save: a name, date and notes, where the money
//                           came from ("available": money already outside the envelopes, or
//                           "income": a new deposit saved with it), and what each envelope got.
//                           Saved and undone only through POST /api/fills and
//                           POST /api/fills/{id}/undo, which change the month's allocations too.
// fills.lines               [{ envelope, mode: "add" | "set", amount, added }]. `amount` is what
//                           was typed; `added` is what went in (for "set", the amount minus the
//                           envelope's balance, so it can be negative).
// budgets.available_adjust  a correction to "Available" (money outside the envelopes) made in
//                           that month, so the app's figure matches the bank.

const HH = "@request.auth.household";
const MINE = '@request.auth.id != "" && owner = ' + HH;

migrate(
  (app) => {
    const users = app.findCollectionByNameOrId("users");
    const budgets = app.findCollectionByNameOrId("budgets");
    const transactions = app.findCollectionByNameOrId("transactions");

    budgets.fields.add(new NumberField({ name: "available_adjust" }));
    app.save(budgets);

    const fills = new Collection({
      type: "base",
      name: "fills",
      listRule: MINE,
      viewRule: MINE,
      createRule: null,
      updateRule: null,
      deleteRule: null,
      fields: [
        { name: "owner", type: "relation", collectionId: users.id, maxSelect: 1, cascadeDelete: true, required: true },
        { name: "budget", type: "relation", collectionId: budgets.id, maxSelect: 1, cascadeDelete: true, required: true },
        { name: "name", type: "text", max: 120 },
        { name: "date", type: "date" },
        { name: "notes", type: "text", max: 2000 },
        { name: "source", type: "select", maxSelect: 1, values: ["available", "income"] },
        { name: "transaction", type: "relation", collectionId: transactions.id, maxSelect: 1, cascadeDelete: false },
        { name: "lines", type: "json", maxSize: 200000 },
        { name: "total", type: "number" },
        { name: "created", type: "autodate", onCreate: true, onUpdate: false },
        { name: "updated", type: "autodate", onCreate: true, onUpdate: true },
      ],
      indexes: ["CREATE INDEX idx_fills_budget ON fills (budget)"],
    });
    app.save(fills);
  },
  (app) => {
    app.delete(app.findCollectionByNameOrId("fills"));
    const budgets = app.findCollectionByNameOrId("budgets");
    budgets.fields.removeByName("available_adjust");
    app.save(budgets);
  },
);
