defmodule SwarmCode.Daemon.Schema.Contract do
  @moduledoc "Immutable identities of the audited desktop schema lineages."

  @legacy %{
    commit: "dbb8804b3d7293178e571fa7afdf6bd47d06a51c",
    name: "desktop-dbb8804b",
    migration_count: 43,
    migration_set_sha256: "408afb8e6eb422c8df50fe65536a08f853475c162d584db45b4af708274fd1d0",
    final_schema_sha256: "cb75e8448370fa9ca8c1f25969e1b491b035046e87f8b92374f5a1c704304db3",
    lineage_sha256: "2339aca6efb5527447be628cda89934787ef7127179d600aabcd714b9089c756",
    last_version: 20_260_926_000_000,
    last_filename: "20260926000000_supersede_on_edit.exs",
    last_source_sha256: "9343537359fd75470d78bf4d72da4de5180ceb0e3b39d379e6c1348bc5fa4128",
    snapshot_versions: [20_260_923_000_000, 20_260_924_000_000, 20_260_926_000_000]
  }
  @previous %{
    commit: "fb1b4ff82354ac8ff2e82d4f6516121fd55ff212",
    name: "desktop-fb1b4ff",
    migration_count: 46,
    migration_set_sha256: "f04a55a27d1fee6a3192c6ff277993d4ab5a8f6414896e2be87dc3a41f48b75f",
    final_schema_sha256: "0f4b2b71ccd619b82a355062cfa405fc64b6cf982d6d2917631c57d688e833ea",
    lineage_sha256: "9369f60399bd6c15e38180eaf628ebb31c381b34806c37cf92617d7d4bed5d43",
    last_version: 20_260_929_000_000,
    last_filename: "20260929000000_bench_layout.exs",
    last_source_sha256: "d2b8980ec14149a54a005d2cf91c6761897e209680acf6b215171be20828eba2",
    snapshot_versions: [
      20_260_923_000_000,
      20_260_924_000_000,
      20_260_926_000_000,
      20_260_927_000_000,
      20_260_928_000_000,
      20_260_929_000_000
    ]
  }
  @ccb1973 %{
    commit: "ccb19732c7225a6bc88556f8f743bab7bda41a5b",
    name: "desktop-ccb1973",
    migration_count: 53,
    migration_set_sha256: "16c5bb6d88c007fad7042c6f13afa65455a8a6157e2e86c25d68748d7c984e82",
    final_schema_sha256: "cd6ee5ce99c4adc8587993eb9b4cf4758e7e4e6c31bc28cc64b3df8395777b82",
    lineage_sha256: "007e492e7f3fa431b5da83071d30ccf2db5f9bf536dbda97246fac4454cace8b",
    last_version: 20_261_015_000_003,
    last_filename: "20261015000003_sub_agent_timeout.exs",
    last_source_sha256: "df5bacfee3402e35dcc7c6f1b3a4c944f9ff4359c1920be865b00fe02beb653b",
    snapshot_versions: [
      20_260_923_000_000,
      20_260_924_000_000,
      20_260_926_000_000,
      20_260_927_000_000,
      20_260_928_000_000,
      20_260_929_000_000,
      20_261_015_000_003
    ]
  }
  # Desktop pass 69. The four migrations after ccb1973 are additive (three
  # defaulted `settings` columns and the `messages_fts` FTS5 index with its
  # triggers), so an older desktop keeps working on a database the CLI moved
  # forward: they were the only versions the CLI could run itself.
  @desktop_6dd8d82 %{
    commit: "6dd8d82ef29f9a6608b942259e1801846bb87ed9",
    name: "desktop-6dd8d82",
    migration_count: 57,
    migration_set_sha256: "4c0a8ec7fa4ca33aba4ca17ee300b98e1be008e165e7ff18f69d05943137e23f",
    final_schema_sha256: "a0145e85d9d401c8f95bf724f91d5930694ab6adb487335c7a25857b7a63cc87",
    lineage_sha256: "ffdb70fb5b5d0a9140450bc330cc1ad368a596798300800754eda5c856cc1298",
    last_version: 20_261_017_000_004,
    last_filename: "20261017000004_isolation_backend.exs",
    last_source_sha256: "0051949533fe1318fe94b08f557b4db4b526641ff947fe117f4237e714c8fd16",
    snapshot_versions: [
      20_260_923_000_000,
      20_260_924_000_000,
      20_260_926_000_000,
      20_260_927_000_000,
      20_260_928_000_000,
      20_260_929_000_000,
      20_261_015_000_003,
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004
    ],
    forward_compatible: [
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004
    ]
  }
  # Desktop 0.2.0 (pass 71 + the ncode rename), CLI 0.2.0 (cli020 A3). The one
  # migration after 6dd8d82, `20261018000001_mission_validator_models`, only
  # adds nullable columns (three on `conversations`, three on `settings`), so
  # it joins the additive versions the CLI may run itself after the verified
  # backup (`forward_compatible`, see `Schema.Gate.admit_migration/2`).
  @desktop_4c7c577 %{
    commit: "4c7c577aa909274b009dc1bf0f216e5179acddc9",
    name: "desktop-4c7c577",
    migration_count: 58,
    migration_set_sha256: "32dd14f0d9ad6a4a3c489ccd76da7247982549b8e5e5d499951f77ba629e8779",
    final_schema_sha256: "a95f2a134a2cfb74a6353698992815c16845005536d022587972cfcb9658e9bb",
    lineage_sha256: "e34dfec0ae49da3632e4eefd42fbacf2f946ea2e701ce7de125acd5ac7201d53",
    last_version: 20_261_018_000_001,
    last_filename: "20261018000001_mission_validator_models.exs",
    last_source_sha256: "e2ed2c9f26c8a128f0aa224fe4f3d1aba5b7a76df4a3f3efede97a05bb352ad8",
    snapshot_versions: [
      20_260_923_000_000,
      20_260_924_000_000,
      20_260_926_000_000,
      20_260_927_000_000,
      20_260_928_000_000,
      20_260_929_000_000,
      20_261_015_000_003,
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001
    ],
    forward_compatible: [
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001
    ]
  }

  # Desktop passes 79 and 80 (main 1be615c9). The two migrations after 4c7c577 each add one
  # nullable column (`workflow_runs.approval_override`, `nodes.effort`), so they join the
  # additive versions the CLI may run itself after the verified backup (`forward_compatible`).
  @desktop_1be615c %{
    commit: "1be615c94b26b011b80fb1702c39799226eaf4c8",
    name: "desktop-1be615c",
    migration_count: 60,
    migration_set_sha256: "26c865d4c000ea169083c5b4ad7ef3c4e409b15b29644f3e851796d1e7e8a00b",
    final_schema_sha256: "4b327263f43109b3cee24a27d22848565a697d2878db44f4bf5b4c2eb04e68fa",
    lineage_sha256: "8c8fe852966525d448f8cbf24c45ede4781ab5e6b3c5b5e5717b999777d0d14b",
    last_version: 20_261_125_051_910,
    last_filename: "20261125051910_node_effort.exs",
    last_source_sha256: "cb23f9e416b15395942bd96535523999132957b5b16fc8ef6fb393be70d84691",
    snapshot_versions: [
      20_260_923_000_000,
      20_260_924_000_000,
      20_260_926_000_000,
      20_260_927_000_000,
      20_260_928_000_000,
      20_260_929_000_000,
      20_261_015_000_003,
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001,
      20_261_124_143_329,
      20_261_125_051_910
    ],
    forward_compatible: [
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001,
      20_261_124_143_329,
      20_261_125_051_910
    ]
  }

  # Desktop Wave 3 perf indexes (main d243360c). Adds/replaces indexes only
  # (additive, reversible), so it joins `forward_compatible`.
  @desktop_d243360 %{
    commit: "d243360c760c136c705010209603d3590ee249e6",
    name: "desktop-d243360",
    migration_count: 61,
    migration_set_sha256: "533f76a37b457b7d833b56993739b67b0ebf3a70370860f8bf162c0ebd9d311a",
    final_schema_sha256: "c0fabe090108ad9b2542149d39dce92a5be940323f96b56fc6dc3f8a4239b193",
    lineage_sha256: "68a585696fd4e733f49cd57939d55bcd4455faf6aea71b4f877e7b69fd81300f",
    last_version: 20_261_222_000_000,
    last_filename: "20261222000000_wave3_perf_indexes.exs",
    last_source_sha256: "b6e29280ef8fd2cf65b352e2152bf0bd1b4f4b79979e445fa614004625a08d4a",
    snapshot_versions: [
      20_260_923_000_000,
      20_260_924_000_000,
      20_260_926_000_000,
      20_260_927_000_000,
      20_260_928_000_000,
      20_260_929_000_000,
      20_261_015_000_003,
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001,
      20_261_124_143_329,
      20_261_125_051_910,
      20_261_222_000_000
    ],
    forward_compatible: [
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001,
      20_261_124_143_329,
      20_261_125_051_910,
      20_261_222_000_000
    ]
  }

  # Desktop pass 91 (archived sessions). One nullable column (`conversations.archived_at`)
  # and its partial index, so it joins `forward_compatible`.
  @current %{
    commit: "8f97fff2e21023be95251d8df7b05d680474dac0",
    name: "desktop-8f97fff",
    migration_count: 62,
    migration_set_sha256: "a9f0563239c2199bab69a5d2743d05a97a1f0c714a3113d891da098ae08c2262",
    final_schema_sha256: "d6a341d46904b996bf00b87e389fc21b818493c6aa4260f3b001b48916a82c2f",
    lineage_sha256: "04c99b537e8b3c2b9239bc1f2342a5684498a2261f54c04f6d6877177087f300",
    last_version: 20_261_223_120_000,
    last_filename: "20261223120000_conversation_archived_at.exs",
    last_source_sha256: "61023ab0fb6b58da0059460bcf31736b696ddab7cc30d992902d9dae95219bab",
    snapshot_versions: [
      20_260_923_000_000,
      20_260_924_000_000,
      20_260_926_000_000,
      20_260_927_000_000,
      20_260_928_000_000,
      20_260_929_000_000,
      20_261_015_000_003,
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001,
      20_261_124_143_329,
      20_261_125_051_910,
      20_261_222_000_000,
      20_261_223_120_000
    ],
    forward_compatible: [
      20_261_015_000_004,
      20_261_016_000_001,
      20_261_016_000_002,
      20_261_017_000_004,
      20_261_018_000_001,
      20_261_124_143_329,
      20_261_125_051_910,
      20_261_222_000_000,
      20_261_223_120_000
    ]
  }

  @spec current() :: map()
  def current, do: @current

  @spec fetch(term()) :: {:ok, map()} | :error
  def fetch("dbb8804b3d7293178e571fa7afdf6bd47d06a51c"), do: {:ok, @legacy}
  def fetch("fb1b4ff82354ac8ff2e82d4f6516121fd55ff212"), do: {:ok, @previous}
  def fetch("ccb19732c7225a6bc88556f8f743bab7bda41a5b"), do: {:ok, @ccb1973}
  def fetch("6dd8d82ef29f9a6608b942259e1801846bb87ed9"), do: {:ok, @desktop_6dd8d82}
  def fetch("4c7c577aa909274b009dc1bf0f216e5179acddc9"), do: {:ok, @desktop_4c7c577}
  def fetch("1be615c94b26b011b80fb1702c39799226eaf4c8"), do: {:ok, @desktop_1be615c}
  def fetch("d243360c760c136c705010209603d3590ee249e6"), do: {:ok, @desktop_d243360}
  def fetch("8f97fff2e21023be95251d8df7b05d680474dac0"), do: {:ok, @current}
  def fetch(_), do: :error

  @spec maximum_migrations() :: pos_integer()
  def maximum_migrations, do: @current.migration_count

  @doc false
  @spec lineage_sha256([map()]) :: binary()
  def lineage_sha256(entries) do
    entries
    |> Enum.map(fn entry ->
      # Both consumers validate the closed true readability flag before this
      # digest: the generator's audited output and MigrationManifest.Entry.
      [
        Integer.to_string(entry.version),
        entry.filename,
        entry.source_sha256,
        entry.schema_sha256,
        "true"
      ]
      |> Enum.map(fn field -> [Integer.to_string(byte_size(field)), ?:, field, ?\n] end)
    end)
    |> IO.iodata_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end
end
