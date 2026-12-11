mod common;

use std::path::Path;

use axum::http::StatusCode;
use serde_json::json;
use sqlx::migrate::Migrator;
use sqlx::sqlite::SqlitePoolOptions;

use common::TestApp;
use dane_tasks_api::db;
use dane_tasks_shared::{ErrorCode, Folder, Item, List, StateResponse};

async fn create_folder(app: &TestApp, name: &str, sort_order: i64) -> Folder {
    app.post(
        "/api/folders",
        json!({ "name": name, "sort_order": sort_order }),
    )
    .await
    .expect_status(StatusCode::CREATED)
    .json()
}

async fn list_at(app: &TestApp, name: &str, sort_order: i64) -> List {
    app.post(
        "/api/lists",
        json!({ "name": name, "sort_order": sort_order }),
    )
    .await
    .expect_status(StatusCode::CREATED)
    .json()
}

/// Top-level names in sidebar order (without the Inbox), with each folder's lists in brackets.
fn sidebar(state: &StateResponse) -> Vec<String> {
    let key = |rank: i64, created: &str, id: &str| (rank, created.to_owned(), id.to_owned());
    let mut top: Vec<_> = state
        .folders
        .iter()
        .map(|folder| {
            let mut members: Vec<&List> = state
                .lists
                .iter()
                .filter(|list| list.folder_id.as_ref() == Some(&folder.id))
                .collect();
            members.sort_by_key(|list| {
                key(
                    list.sort_order,
                    &list.created_at.to_string(),
                    list.id.as_str(),
                )
            });
            let names: Vec<&str> = members.iter().map(|list| list.name.as_str()).collect();
            (
                key(
                    folder.sort_order,
                    &folder.created_at.to_string(),
                    folder.id.as_str(),
                ),
                format!("{}[{}]", folder.name, names.join(",")),
            )
        })
        .chain(
            state
                .lists
                .iter()
                .filter(|list| list.folder_id.is_none() && list.name != "Inbox")
                .map(|list| {
                    (
                        key(
                            list.sort_order,
                            &list.created_at.to_string(),
                            list.id.as_str(),
                        ),
                        list.name.clone(),
                    )
                }),
        )
        .collect();
    top.sort();
    top.into_iter().map(|(_, name)| name).collect()
}

#[tokio::test]
async fn folders_can_be_created_renamed_and_listed_in_state() {
    let app = TestApp::new().await;

    let folder = create_folder(&app, "  Work ", 2).await;
    assert_eq!(folder.name, "Work");
    assert_eq!(folder.sort_order, 2);

    app.post("/api/folders", json!({ "name": "work" }))
        .await
        .expect_status(StatusCode::CREATED);
    app.post("/api/folders", json!({ "name": "Work" }))
        .await
        .expect_error(StatusCode::CONFLICT, ErrorCode::Conflict);
    app.post("/api/folders", json!({ "name": "  " }))
        .await
        .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);

    let renamed: Folder = app
        .patch(
            &format!("/api/folders/{}", folder.id),
            json!({ "name": "Office", "sort_order": -1 }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(renamed.name, "Office");
    assert_eq!(renamed.sort_order, -1);

    app.patch("/api/folders/missing", json!({ "name": "x" }))
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    app.delete("/api/folders/missing")
        .await
        .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);

    let state = app.state().await;
    let names: Vec<&str> = state.folders.iter().map(|f| f.name.as_str()).collect();
    assert_eq!(names, ["Office", "work"]);
    assert!(state.lists.iter().all(|list| list.folder_id.is_none()));
}

#[tokio::test]
async fn lists_move_into_out_of_and_between_folders() {
    let app = TestApp::new().await;
    let home = create_folder(&app, "Home", -3).await;
    let work = create_folder(&app, "Work", -1).await;
    let solo = list_at(&app, "Solo", -2).await;

    let created: List = app
        .post(
            "/api/lists",
            json!({ "name": "Chores", "folder_id": home.id, "sort_order": 0 }),
        )
        .await
        .expect_status(StatusCode::CREATED)
        .json();
    assert_eq!(created.folder_id.as_ref(), Some(&home.id));
    assert_eq!(
        sidebar(&app.state().await),
        ["Home[Chores]", "Solo", "Work[]"]
    );

    let moved: List = app
        .patch(
            &format!("/api/lists/{}", solo.id),
            json!({ "folder_id": work.id, "sort_order": -1 }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(moved.folder_id.as_ref(), Some(&work.id));
    assert_eq!(moved.name, "Solo");

    app.patch(
        &format!("/api/lists/{}", created.id),
        json!({ "folder_id": work.id, "sort_order": -2 }),
    )
    .await
    .expect_status(StatusCode::OK);
    assert_eq!(sidebar(&app.state().await), ["Home[]", "Work[Chores,Solo]"]);

    // A rename leaves the folder alone; null moves the list back to the top level.
    let renamed: List = app
        .patch(
            &format!("/api/lists/{}", solo.id),
            json!({ "name": "Solo 2" }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(renamed.folder_id.as_ref(), Some(&work.id));
    app.patch(
        &format!("/api/lists/{}", solo.id),
        json!({ "folder_id": null, "sort_order": -2 }),
    )
    .await
    .expect_status(StatusCode::OK);
    assert_eq!(
        sidebar(&app.state().await),
        ["Home[]", "Solo 2", "Work[Chores]"]
    );

    app.patch(
        &format!("/api/lists/{}", solo.id),
        json!({ "folder_id": "missing" }),
    )
    .await
    .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
    app.post(
        "/api/lists",
        json!({ "name": "Ghost", "folder_id": "missing" }),
    )
    .await
    .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);

    let inbox = app.inbox().await;
    app.patch(
        &format!("/api/lists/{}", inbox.id),
        json!({ "folder_id": home.id }),
    )
    .await
    .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    assert_eq!(app.inbox().await.folder_id, None);
}

#[tokio::test]
async fn deleting_a_folder_keeps_its_lists_at_its_position() {
    let app = TestApp::new().await;
    let first = list_at(&app, "First", -4).await;
    let folder = create_folder(&app, "Projects", -3).await;
    let last = list_at(&app, "Last", -2).await;
    let other = create_folder(&app, "Other", -1).await;

    let alpha = list_at(&app, "Alpha", -2).await;
    let beta = list_at(&app, "Beta", -1).await;
    let kept = list_at(&app, "Kept", 0).await;
    for (list, parent, rank) in [
        (&beta, &folder, -2),
        (&alpha, &folder, -1),
        (&kept, &other, -1),
    ] {
        app.patch(
            &format!("/api/lists/{}", list.id),
            json!({ "folder_id": parent.id, "sort_order": rank }),
        )
        .await
        .expect_status(StatusCode::OK);
    }
    let section = app.create_section(&alpha, "Later").await;
    let task: Item = app
        .create_item(json!({
            "list_id": alpha.id, "section_id": section.id, "title": "Keep me",
            "notes": "n", "priority": 2, "due_at": "2026-12-20T17:00:00Z",
        }))
        .await;
    let done: Item = app
        .create_item(json!({ "list_id": beta.id, "title": "Done one" }))
        .await;
    app.post(&format!("/api/items/{}/complete", done.id), json!({}))
        .await
        .expect_status(StatusCode::OK);

    assert_eq!(
        sidebar(&app.state().await),
        ["First", "Projects[Beta,Alpha]", "Last", "Other[Kept]"]
    );

    app.delete(&format!("/api/folders/{}", folder.id))
        .await
        .expect_status(StatusCode::NO_CONTENT);

    let state = app.state().await;
    assert_eq!(
        sidebar(&state),
        ["First", "Beta", "Alpha", "Last", "Other[Kept]"]
    );
    assert!(state.folders.iter().all(|f| f.id != folder.id));

    // Ranks are index - count over the five top-level entries.
    let rank = |name: &str| {
        state
            .lists
            .iter()
            .find(|list| list.name == name)
            .map(|list| list.sort_order)
    };
    assert_eq!(rank("First"), Some(-5));
    assert_eq!(rank("Beta"), Some(-4));
    assert_eq!(rank("Alpha"), Some(-3));
    assert_eq!(rank("Last"), Some(-2));
    assert_eq!(
        rank("Kept"),
        Some(-1),
        "lists in other folders keep their rank"
    );
    assert_eq!(state.folders[0].sort_order, -1);
    assert_eq!(first.name, "First");
    assert_eq!(last.name, "Last");

    // The lists keep their sections and tasks, open and completed.
    assert!(state.sections.iter().any(|s| s.id == section.id));
    let kept_task = state
        .items
        .iter()
        .find(|item| item.id == task.id)
        .expect("task kept");
    assert_eq!(kept_task, &task);
    let kept_done = state
        .items
        .iter()
        .find(|item| item.id == done.id)
        .expect("completed task kept");
    assert!(kept_done.completed_at.is_some());
    assert_eq!(kept_done.list_id, beta.id);
}

#[tokio::test]
async fn inbox_cannot_have_sections() {
    let app = TestApp::new().await;
    let inbox = app.inbox().await;

    app.post(
        "/api/sections",
        json!({ "list_id": inbox.id, "name": "Later" }),
    )
    .await
    .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);

    // A section of another list cannot be used in the Inbox either.
    let work = app.create_list("Work").await;
    let section = app.create_section(&work, "Soon").await;
    app.post(
        "/api/items",
        json!({ "list_id": inbox.id, "section_id": section.id, "title": "x" }),
    )
    .await
    .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);
    let item = app
        .create_item(json!({ "list_id": work.id, "section_id": section.id, "title": "y" }))
        .await;
    app.patch(
        &format!("/api/items/{}", item.id),
        json!({ "list_id": inbox.id, "section_id": section.id }),
    )
    .await
    .expect_error(StatusCode::BAD_REQUEST, ErrorCode::InvalidRequest);

    // Moving a sectioned task into the Inbox drops its section.
    let moved: Item = app
        .patch(
            &format!("/api/items/{}", item.id),
            json!({ "list_id": inbox.id }),
        )
        .await
        .expect_status(StatusCode::OK)
        .json();
    assert_eq!(moved.section_id, None);

    app.post(
        "/api/sections",
        json!({ "list_id": "missing", "name": "x" }),
    )
    .await
    .expect_error(StatusCode::NOT_FOUND, ErrorCode::NotFound);
}

/// Builds a database with only the first migration, as a server from before folders left it.
#[tokio::test]
async fn upgrade_flattens_inbox_and_keeps_every_task() {
    let dir = tempfile::tempdir().expect("temporary directory");
    let url = format!(
        "sqlite://{}?mode=rwc",
        dir.path().join("tasks.db").display()
    );

    let old_migrations = dir.path().join("old-migrations");
    std::fs::create_dir(&old_migrations).expect("migration directory");
    let initial = "20261209120000_initial_schema.sql";
    std::fs::copy(
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("migrations")
            .join(initial),
        old_migrations.join(initial),
    )
    .expect("copy initial migration");

    let old = SqlitePoolOptions::new()
        .connect(&url)
        .await
        .expect("old database");
    Migrator::new(old_migrations.as_path())
        .await
        .expect("old migrator")
        .run(&old)
        .await
        .expect("old schema");
    sqlx::raw_sql(
        "INSERT INTO lists (id, name, sort_order, created_at) VALUES
           ('inbox', 'Inbox', 0, '2025-01-01T00:00:00Z'),
           ('work', 'Work', 1, '2025-01-01T00:00:00Z');
         INSERT INTO sections (id, list_id, name, sort_order, created_at) VALUES
           ('in-a', 'inbox', 'Errands', 0, '2025-01-01T00:00:00Z'),
           ('in-b', 'inbox', 'Someday', 1, '2025-01-01T00:00:00Z'),
           ('work-a', 'work', 'Soon', 0, '2025-01-01T00:00:00Z');
         INSERT INTO items (id, list_id, section_id, title, notes, priority, sort_order,
                            due_at, completed_at, created_at, updated_at) VALUES
           ('i1', 'inbox', 'in-a', 'Open in section', 'n1', 2, -3, '2026-01-02T17:00:00Z',
            NULL, '2025-01-01T00:00:00Z', '2025-01-02T00:00:00Z'),
           ('i2', 'inbox', 'in-b', 'Old completed', '', 0, 7, NULL,
            '2025-02-01T00:00:00Z', '2025-01-01T00:00:00Z', '2025-02-01T00:00:00Z'),
           ('i3', 'inbox', NULL, 'Loose', '', 1, 0, NULL,
            NULL, '2025-01-01T00:00:00Z', '2025-01-01T00:00:00Z'),
           ('w1', 'work', 'work-a', 'Work task', '', 0, -1, NULL,
            NULL, '2025-01-01T00:00:00Z', '2025-01-01T00:00:00Z');",
    )
    .execute(&old)
    .await
    .expect("old data");
    old.close().await;

    let pool = db::connect(&url).await.expect("upgraded database");

    let sections: Vec<(String, String)> =
        sqlx::query_as("SELECT id, list_id FROM sections ORDER BY id")
            .fetch_all(&pool)
            .await
            .expect("sections");
    assert_eq!(sections, [("work-a".to_owned(), "work".to_owned())]);

    #[allow(clippy::type_complexity, reason = "one row of a test query")]
    let items: Vec<(
        String,
        String,
        Option<String>,
        String,
        i64,
        i64,
        Option<String>,
        String,
    )> = sqlx::query_as(
        "SELECT id, list_id, section_id, title, priority, sort_order, completed_at, updated_at
             FROM items ORDER BY id",
    )
    .fetch_all(&pool)
    .await
    .expect("items");
    let row = |id: &str,
               list: &str,
               section: Option<&str>,
               title: &str,
               priority,
               rank,
               done: Option<&str>,
               updated: &str| {
        (
            id.to_owned(),
            list.to_owned(),
            section.map(str::to_owned),
            title.to_owned(),
            priority,
            rank,
            done.map(str::to_owned),
            updated.to_owned(),
        )
    };
    assert_eq!(
        items,
        [
            row(
                "i1",
                "inbox",
                None,
                "Open in section",
                2,
                -3,
                None,
                "2025-01-02T00:00:00Z"
            ),
            row(
                "i2",
                "inbox",
                None,
                "Old completed",
                0,
                7,
                Some("2025-02-01T00:00:00Z"),
                "2025-02-01T00:00:00Z"
            ),
            row(
                "i3",
                "inbox",
                None,
                "Loose",
                1,
                0,
                None,
                "2025-01-01T00:00:00Z"
            ),
            row(
                "w1",
                "work",
                Some("work-a"),
                "Work task",
                0,
                -1,
                None,
                "2025-01-01T00:00:00Z"
            ),
        ]
    );

    let folders: Vec<Option<String>> = sqlx::query_scalar("SELECT folder_id FROM lists")
        .fetch_all(&pool)
        .await
        .expect("lists");
    assert_eq!(folders, [None, None]);
    let inbox_count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM lists WHERE name = 'Inbox'")
        .fetch_one(&pool)
        .await
        .expect("Inbox count");
    assert_eq!(inbox_count, 1);
}
