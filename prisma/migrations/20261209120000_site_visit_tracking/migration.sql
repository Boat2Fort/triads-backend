-- Visitor counting moves from the /magazine route to every load of the Daily site.
-- Counting restarts from zero at this deploy (the Tracking start).
DELETE FROM "magazine_visits";
ALTER TABLE "magazine_visits" RENAME TO "site_visits";
ALTER TABLE "site_visits" RENAME CONSTRAINT "magazine_visits_pkey" TO "site_visits_pkey";

CREATE TABLE "visit_tracking" (
  "id" INTEGER PRIMARY KEY DEFAULT 1 CHECK ("id" = 1),
  "startedAt" TIMESTAMP(3) NOT NULL DEFAULT CURRENT_TIMESTAMP
);
INSERT INTO "visit_tracking" ("id") VALUES (1);
