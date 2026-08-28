/**
 * ChatterMigrationStep1Batch
 *
 * 【Step1】非プライマリ取引先のFeedItemを
 * プライマリ取引先に新規作成（DML insert）する。
 * CreatedById・CreatedDateを元の投稿者・投稿日時で維持する。
 * メンションはテキストとして移行される（リンクなし）。
 * 移行ログ（ChatterMigrationLog__c）を作成する。
 * 完了後、Step2Batchを自動起動する。
 *
 * 【R1】失敗を Database.Stateful で溜め、finish で1通だけ通知する。
 * Step1 の FeedItem insert 失敗は該当ログが作られないため、記録先はメール通知のみ。
 */
public class ChatterMigrationStep1Batch implements Database.Batchable<SObject>, Database.Stateful {
  // 非プライマリ取引先Idのセット
  private Set<Id> sourceAccountIds;
  // 非プライマリ取引先Id → プライマリ取引先Id のマッピング
  private Map<Id, Id> sourceToTargetMap;
  // 移行対象外のFeedItemタイプ
  private static final List<String> EXCLUDED_TYPES = new List<String>{
    'TrackedChange',
    'CreateRecordEvent'
  };

  // === R1: 通知用のフェーズ名 ===
  private static final String PHASE = 'Step1（投稿のコピー）';

  // === R1: エラー集計（共有ヘルパー / Database.Stateful でチャンクを跨いで保持する） ===
  private ChatterMigrationNotifier.Collector errors = new ChatterMigrationNotifier.Collector();

  /**
   * コンストラクタ
   * 対象取引先のMergeCRM__cからプライマリ取引先を特定しマッピングを構築。
   */
  public ChatterMigrationStep1Batch(Set<Id> sourceAccountIds) {
    this.sourceAccountIds = sourceAccountIds;
    this.sourceToTargetMap = new Map<Id, Id>();

    // 非プライマリ取引先を取得
    List<Account> sourceAccounts = [
      SELECT Id, MergeCRM__c
      FROM Account
      WHERE Id IN :sourceAccountIds
    ];

    // MergeCRM__cの値（= プライマリのCrmCode__c）を収集
    Set<String> targetCrmCodes = new Set<String>();
    for (Account a : sourceAccounts) {
      if (String.isNotBlank(a.MergeCRM__c)) {
        targetCrmCodes.add(a.MergeCRM__c);
      }
    }

    // プライマリ取引先を特定（CrmCode__cで検索）
    // 【追加条件】プライマリ側も MergeCRM__c = 自身の CrmCode__c で
    // 「マージ先として確定」されている必要がある（双方向同意）。
    // 未確定のプライマリには移行を実施しない（Schedulerでも同様の制御をしているが、
    // このConstructorは外部から直接呼ばれる経路もあるため二重で防御する）。
    Map<String, Id> crmCodeToAccountId = new Map<String, Id>();
    if (!targetCrmCodes.isEmpty()) {
      for (Account pa : [
        SELECT Id, CrmCode__c, MergeCRM__c
        FROM Account
        WHERE CrmCode__c IN :targetCrmCodes
      ]) {
        if (pa.MergeCRM__c == pa.CrmCode__c) {
          crmCodeToAccountId.put(pa.CrmCode__c, pa.Id);
        } else {
          System.debug(
            'Primary未確定（MergeCRM≠CrmCode）でスキップ: ' +
              pa.CrmCode__c +
              ' / MergeCRM=' +
              pa.MergeCRM__c
          );
        }
      }
    }

    // マッピング構築：非プライマリId → プライマリId
    for (Account a : sourceAccounts) {
      Id targetId = crmCodeToAccountId.get(a.MergeCRM__c);
      if (targetId != null) {
        this.sourceToTargetMap.put(a.Id, targetId);
      }
    }
  }

  /**
   * start: 対象FeedItemを取得（TrackedChange, CreateRecordEvent除外）
   *
   * 注: 冪等性ガードは execute 内で行う。
   * SOQL 側で「既存Log にあるFeedItemを除外」したいが、FeedItemId__c が
   * テキスト型のためサブクエリでの除外ができない。代替として、execute内で
   * 既存ログ Map と照合してスキップする。
   */
  public Database.QueryLocator start(Database.BatchableContext bc) {
    return Database.getQueryLocator(
      [
        SELECT
          Id,
          ParentId,
          Body,
          Title,
          Type,
          LinkUrl,
          IsRichText,
          CreatedById,
          CreatedDate
        FROM FeedItem
        WHERE ParentId IN :sourceAccountIds AND Type NOT IN :EXCLUDED_TYPES
      ]
    );
  }

  /**
   * execute: FeedItemをDMLで新規作成し、ログを記録する。
   * CreatedById・CreatedDateを元の値で設定する。
   *
   * 【冪等性ガード】
   * 既に ChatterMigrationLog__c に登録済みの旧FeedItem は重複登録を避けるため
   * スキップする（Scheduler のセルフヒーリング等で同じAccountが2回拾われても
   * 重複FeedItemを生成しないため）。
   */
  public void execute(Database.BatchableContext bc, List<FeedItem> scope) {
    // === 冪等性ガード: 既存ログにある旧FeedItemIdを抽出 ===
    Set<String> scopeOldIds = new Set<String>();
    for (FeedItem fi : scope)
      scopeOldIds.add(String.valueOf(fi.Id));

    Set<String> alreadyMigratedIds = new Set<String>();
    for (ChatterMigrationLog__c existing : [
      SELECT FeedItemId__c
      FROM ChatterMigrationLog__c
      WHERE FeedItemId__c IN :scopeOldIds AND RolledBack__c = FALSE
    ]) {
      alreadyMigratedIds.add(existing.FeedItemId__c);
    }

    List<FeedItem> newFeedItems = new List<FeedItem>();
    // 新FeedItemのインデックス → 旧FeedItem のマッピング（ログ用）
    List<FeedItem> oldFeedItemsOrdered = new List<FeedItem>();

    for (FeedItem oldFi : scope) {
      // 既に移行済みならスキップ
      if (alreadyMigratedIds.contains(String.valueOf(oldFi.Id))) {
        System.debug('冪等性ガード: 既存ログあり → スキップ OldId=' + oldFi.Id);
        continue;
      }

      Id targetId = sourceToTargetMap.get(oldFi.ParentId);
      if (targetId == null)
        continue;

      FeedItem newFi = new FeedItem();
      newFi.ParentId = targetId; // プライマリ取引先に紐づけ
      newFi.Body = oldFi.Body; // 本文コピー（メンションはテキスト）
      newFi.Title = oldFi.Title;
      newFi.Type = oldFi.Type;
      newFi.LinkUrl = oldFi.LinkUrl;
      newFi.IsRichText = oldFi.IsRichText; // リッチテキストフラグ維持
      newFi.CreatedById = oldFi.CreatedById; // 元の投稿者
      newFi.CreatedDate = oldFi.CreatedDate; // 元の投稿日時

      newFeedItems.add(newFi);
      oldFeedItemsOrdered.add(oldFi);
    }

    if (newFeedItems.isEmpty())
      return;

    // DMLで一括insert（部分成功許可）
    List<Database.SaveResult> results = Database.insert(newFeedItems, false);

    // ログ作成（成功したもののみ）
    List<ChatterMigrationLog__c> logs = new List<ChatterMigrationLog__c>();
    for (Integer i = 0; i < results.size(); i++) {
      if (results[i].isSuccess()) {
        FeedItem oldFi = oldFeedItemsOrdered[i];
        logs.add(
          new ChatterMigrationLog__c(
            FeedItemId__c = oldFi.Id,
            NewFeedItemId__c = results[i].getId(),
            SourceAccount__c = oldFi.ParentId,
            TargetAccount__c = sourceToTargetMap.get(oldFi.ParentId),
            Step1Complete__c = true,
            Step2Complete__c = false,
            Step3Complete__c = false,
            RolledBack__c = false
          )
        );
      } else {
        // R1: この投稿はログが作られないため、記録先はメール通知のみ
        errors.record(
          '投稿のコピー失敗: ' + results[i].getErrors()[0].getMessage(),
          oldFeedItemsOrdered[i].ParentId
        );
      }
    }

    if (!logs.isEmpty()) {
      // partial=false で部分成功許可（1件失敗で全件ロールバックを避ける）
      List<Database.SaveResult> logResults = Database.insert(logs, false);
      for (Integer i = 0; i < logResults.size(); i++) {
        if (!logResults[i].isSuccess()) {
          // R1: ログ自体が作れていないので記録先はメール通知のみ
          errors.record(
            '移行ログの作成失敗: ' + logResults[i].getErrors()[0].getMessage(),
            logs[i].SourceAccount__c
          );
        }
      }
    }
  }

  /**
   * finish: Step1完了 → Step1_5Batchを自動起動。
   * Step1.5 で Event.ChatterId__c / WhatId / Destination__c を新Account側に付け替えてから
   * Step2 (Comment/Attachment 移行) へ進む。
   * 失敗してもSchedulerのセルフヒーリングで次サイクルに拾われるので例外は握りつぶす。
   */
  public void finish(Database.BatchableContext bc) {
    System.debug('=== Step1 完了 → Step1.5 起動 ===');
    try {
      Database.executeBatch(
        new ChatterMigrationStep1_5Batch(sourceAccountIds),
        200
      );
    } catch (Exception e) {
      System.debug(
        'Step1.5 起動失敗（Schedulerが次回拾います）: ' + e.getMessage()
      );
    }

    // === R1: 失敗があればここで1通だけ通知する（0件なら無音） ===
    // Notifier は例外を投げない設計。上の executeBatch より後に呼ぶことで
    // 万一の失敗でもチェーンの起動が巻き戻らないようにしている。
    ChatterMigrationNotifier.notifyIfAny(PHASE, errors);
  }
}
