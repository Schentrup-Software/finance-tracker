/// <reference path="../pb_data/types.d.ts" />

// Mortgage interest on the Taxes tab.
//
// assets.residence               for real estate: the main home, a second home or a rental.
//                                Mortgage interest on the main and second home is itemized;
//                                a rental's goes on Schedule E instead.
// tax_years.mortgage_interest    Form 1098 box 1 per loan, { "<debt id>": 12345.67 }. A loan
//                                with no figure here uses the app's estimate.

migrate(
  (app) => {
    const assets = app.findCollectionByNameOrId("assets");
    assets.fields.add(new SelectField({ name: "residence", maxSelect: 1, values: ["primary", "second_home", "rental"] }));
    app.save(assets);

    const years = app.findCollectionByNameOrId("tax_years");
    years.fields.add(new JSONField({ name: "mortgage_interest", maxSize: 20000 }));
    app.save(years);
  },
  (app) => {
    const assets = app.findCollectionByNameOrId("assets");
    assets.fields.removeByName("residence");
    app.save(assets);

    const years = app.findCollectionByNameOrId("tax_years");
    years.fields.removeByName("mortgage_interest");
    app.save(years);
  },
);
