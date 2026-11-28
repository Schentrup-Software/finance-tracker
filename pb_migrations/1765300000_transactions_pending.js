/// <reference path="../pb_data/types.d.ts" />

// Pending bank transactions: SimpleFIN pulls also bring in transactions that haven't posted yet,
// so they come out of their envelope right away. When the bank posts one (sometimes with a new id,
// and a different amount, like a tip), the same transaction is updated and `pending` goes false.

migrate(
  (app) => {
    const c = app.findCollectionByNameOrId("transactions");
    c.fields.add(new BoolField({ name: "pending" }));
    app.save(c);
  },
  (app) => {
    const c = app.findCollectionByNameOrId("transactions");
    c.fields.removeByName("pending");
    app.save(c);
  },
);
