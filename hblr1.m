function [mogParam, lowRankRes, recover] = hblr1(noiseData, opts)
% =========================================================
% --- Optional Parameter Initialization and Validation ---
% =========================================================
if ~isfield(opts, 'lambdaC') || isempty(opts.lambdaC), opts.lambdaC = 1.0; end
if ~isfield(opts, 'alphaSOMF') || isempty(opts.alphaSOMF), opts.alphaSOMF = 1.0; end
if ~isfield(opts, 'T_burn') || isempty(opts.T_burn), opts.T_burn = 50; end      % Burn-in period for the first stage unconstrained optimization

% --- SOMF Filter Window Parameter Settings ---
if isfield(opts, 'somfHalfWidth') && ~isempty(opts.somfHalfWidth) && isnumeric(opts.somfHalfWidth)
    sHW = opts.somfHalfWidth;
else
    sHW = 8;
end
if isfield(opts, 'somfMedianWindow') && ~isempty(opts.somfMedianWindow) && isnumeric(opts.somfMedianWindow)
    sMW = opts.somfMedianWindow;
else
    sMW = 2;
end

% Stage-2 iterations (N_SOMF): Number of fixed update iterations after computing Y_SOMF target
if ~isfield(opts, 'fix_iter') || isempty(opts.fix_iter)
    opts.fix_iter = 2; 
end   

% Dynamic dip field threshold evaluation
if ~isfield(opts, 'Th')
    opts.Th = []; 
end              
use_dynamic_Th = ~isempty(opts.Th);

% =========================================================
[mogParam, lowRankRes, exErrSquare] = hdp_multi_init(noiseData, opts);
iter = 1;
currentTol = Inf;
F = []; 
exLogRes = struct();
use_fixed_somf = false;  
somf_iter = 0;           
Y_second = noiseData(:,:,1);
LRA_result = [];
YSOMF = []; current_LR = []; svdLR = [];
sigma0 = [];

% If dynamic threshold is enabled, compute the initial baseline dip field sigma0
if use_dynamic_Th
    fprintf('Computing baseline dip field sigma0...\n');
    % --- Update dip field parameters ---
    sigma0 = str_dip2d(Y_second, 2, 10, 4, 0.01, 1, 0.000001, [50,50,1], 1);
end

while iter <= opts.itermax
    
    % --- Dynamic Structural Constraint Evaluation ---
    trigger_somf = false;
    
    % Evaluate only at the end of the burn-in period (iter == T_burn)
    if ~use_fixed_somf && (iter == opts.T_burn)
        
        if isempty(LRA_result)
            % --- Compute LRA with 50 iterations ---
            LRA_result = compute_LRA(noiseData, opts, 50);
        end
        svdLR = LRA_result;
        current_second = Y_second - svdLR(:,:,1);
        
        % --- Update dip field parameters ---
        current_dip = str_dip2d(current_second, 2, 10, 4, 0.01, 1, 0.000001, [50,50,1], 1);
        
        if use_dynamic_Th
            % [Mode A] Threshold evaluation using dip field
            delta_sigma = norm(current_dip - sigma0, 'fro') / norm(sigma0, 'fro');
            fprintf('Iter %d (T_burn): delta_sigma = %.4f (Th: %.4f)\n', iter, delta_sigma, opts.Th);
            
            if delta_sigma >= opts.Th
                trigger_somf = true;
            else
                fprintf('Threshold not met. Continuing unconstrained optimization...\n');
            end
        else
            % [Mode B] Direct trigger at T_burn without dynamic threshold
            fprintf('Iter %d (T_burn reached). Direct trigger.\n', iter);
            trigger_somf = true;
        end
    end
    
    % --- Enter Stage-2 fixed updates ---
    if trigger_somf
        fprintf('Activating Phase 2: Computing fixed SOMF structural constraint...\n');
        
        Y_somf = zeros(size(noiseData));
        for k = 1:size(noiseData, 3)
            % Compute dip field and apply filter for each slice independently
            current_second_k = noiseData(:,:,k) - svdLR(:,:,k);
            
            % --- Update dip field parameters ---
            current_dip_k = str_dip2d(current_second_k, 2, 10, 4, 0.01, 1, 0.000001, [50,50,1], 1);
            
            Y_somf(:,:,k) = das_pwsmooth_lop_mf1(current_second_k, current_dip_k, sHW, sMW, 0.01, 0);
        end
        
        use_fixed_somf = true;   
        somf_iter = 1;           
        fixed_Y_somf = Y_somf;   
        YSOMF = Y_somf(:,:,1);
    end
    
    % --- Bayesian Parameter Updates ---
    [mogParam, exLogRes] = hdp_multi_maxv(mogParam, opts, exErrSquare, exLogRes);
    
    if use_fixed_somf
        [mogParam, lowRankRes, exErrSquare, exLogRes] = ...
            hdp_multi_low_rank_somf(noiseData, fixed_Y_somf, mogParam, lowRankRes, opts, exLogRes);
    else
        [mogParam, lowRankRes, exErrSquare, exLogRes] = ...
            hdp_multi_low_rank(noiseData, mogParam, lowRankRes, opts, exLogRes);
    end
    
    [mogParam, exLogGauss] = hdp_multi_exp(mogParam, exErrSquare, exLogRes, opts);
    
    % --- Calculate Variational Lower Bound and Tolerance ---
    if opts.display
        F(iter) = low_bound_multi(mogParam, lowRankRes, opts, exLogGauss, exLogRes);
        if iter > 1
            currentTol = abs(F(iter)-F(iter-1)) / abs(F(iter-1));
            fprintf('Iter=%2d, F=%.4f, tol=%.6f...\n', iter, F(iter), currentTol);
        end
    end
    
    % --- Termination Conditions ---
    if use_fixed_somf
        % Stop when Stage-2 iterations (N_SOMF) are reached or convergence is met after activating the constraint
        if somf_iter >= opts.fix_iter || currentTol < opts.tol
            break;
        end
        somf_iter = somf_iter + 1;
    else
        % Stop if convergence is met after the burn-in period (if constraint is not activated)
        if iter > opts.T_burn && currentTol < opts.tol
            break;
        end
    end
    
    iter = iter + 1;
end
mogParam.F = F;
recover = mtimesx(lowRankRes.L, lowRankRes.R);
end 

% =========================================================================
% ============================ Subroutines ================================
% =========================================================================

% --- compute_LRA function ---
function LRA_result = compute_LRA(noiseData, original_opts, num_iterations)
    lra_opts = original_opts;
    lra_opts.initDim = 5;  % Set rank to 20
    
    [mogParam_lra, lowRankRes_lra, exErrSquare_lra] = hdp_multi_init(noiseData, lra_opts);
    exLogRes_lra = struct();
    
    fprintf('Running LRA processing (rank=20) for %d iterations...\n', num_iterations);
    
    for iter_lra = 1:num_iterations
        [mogParam_lra, exLogRes_lra] = hdp_multi_maxv(mogParam_lra, lra_opts, exErrSquare_lra, exLogRes_lra);
        [mogParam_lra, lowRankRes_lra, exErrSquare_lra, exLogRes_lra] = ...
            hdp_multi_low_rank(noiseData, mogParam_lra, lowRankRes_lra, lra_opts, exLogRes_lra);
        [mogParam_lra, ~] = hdp_multi_exp(mogParam_lra, exErrSquare_lra, exLogRes_lra, lra_opts);
    end
    LRA_result = mtimesx(lowRankRes_lra.L, lowRankRes_lra.R);
    fprintf('LRA processing completed.\n');
end

function [mogParam, lowRankRes, exErrSquare] = hdp_multi_init(noiseData, opts)
    K         = opts.initK;
    T         = opts.initT;
    r       = opts.initDim;
    [D, N, V] = size(noiseData);
    scale2    = sum(noiseData(:).^2)/(D*N*V);
    scale     = sqrt(scale2);
    switch opts.init
        case 1
            L  = randn(D, r, V) * sqrt(scale);
            R  = randn(r, N) * sqrt(scale);
            XReconstruct = mtimesx(L, R); 
            err= noiseData - XReconstruct;  
            if opts.display
                disp('Randomly Initialization.');
            end
        case 2
            noiseResize = reshape(permute(noiseData, [1, 3, 2]), [D*V, N]);
            [LAll, R0, ~,~] = PCA(noiseResize, r);
            R = R0';  
            L = permute(reshape(LAll, [D, V, r]), [1, 3, 2]); 
            XReconstruct = mtimesx(L, R); 
            err= noiseData - XReconstruct;  
            if opts.display
                disp('PCA Initialization.');
            end
        case 3
            noiseResize = reshape(permute(noiseData, [1, 3, 2]), [D*V, N]);
            [A_hat, ~, ~] = inexact_alm_rpca(noiseResize, -1, -1, 100);
            [LAll, R0, ~,~] = PCA(A_hat, r);
            L = permute(reshape(LAll, [D, V, r]), [1, 3, 2]); 
            R = R0';  
            XReconstruct = mtimesx(L, R); 
            err= noiseData - XReconstruct;  
            if opts.display
                disp('RPCA Initialization.');
            end
    end
    sigmaL            = repmat(eye(r)*scale, [1, 1, D, V]);
    sigmaR            = repmat(eye(r)*scale, [1, 1, N]);
    lowRankRes.L      = L;
    lowRankRes.sigmaL = sigmaL;
    lowRankRes.R      = R;
    lowRankRes.sigmaR = sigmaR;
    exErrSquare       = err.^2;
    errMat = reshape(err, [], V);
    rau0 = zeros(D*N, T, V);
    pphi0 = zeros(T, K, V);
    samplek = datasample(errMat(:), K, 'Replace', false); 
    for bb = 1:V
        indexT = randsample(K, T);
        pphi0(:,:,bb) = full(sparse(1:T, indexT, 1, T, K, T));
        m = samplek(indexT);  
        [~, labelT] = max(bsxfun(@minus, m*errMat(:, bb)', 0.5*m.^2), [], 1);
        rau0(:, :, bb) = full(sparse(1:D*N, labelT, 1, D*N, T, D*N));
    end
    mogParam.rau =reshape(rau0, [D, N, T, V]); 
    mogParam.pphi = permute(pphi0, [3, 1, 2]); 
end

function [mogParam, exLogRes] = hdp_multi_maxv(mogParam, opts, exErrSquare, exLogRes)
    [D, N, V] = size(exErrSquare);
    T = opts.initT;
    K = opts.initK;
    
    numVT = sum(sum(permute(mogParam.rau, [4, 3, 1, 2]), 4), 3); 
    rrPi1 = numVT + 1;  
    if ~isfield(mogParam, 'alpha')
        mogParam.alpha = opts.m0 /opts.n0 * ones(V, 1);
    end
    rrPi2              = bsxfun(@minus, sum(numVT,2), cumsum(numVT,2)) + repmat(mogParam.alpha, [1, T]); 
    temp               = psi(rrPi1 + rrPi2);
    mogParam.rrPi1 = rrPi1;
    mogParam.rrPi2 = rrPi2;
    exLogRes.LogPiPie  = psi(rrPi1) - temp; 
    exLogRes.LogPiPie1 = psi(rrPi2) - temp; 
    cumExLogPiPie1 = [zeros(V, 1) cumsum(exLogRes.LogPiPie1(:, 1:(end-1)), 2)];
    exLogRes.LogPi = exLogRes.LogPiPie + cumExLogPiPie1;
    exLogRes.LogPi = bsxfun(@rdivide, exLogRes.LogPi, sum(exLogRes.LogPi, 2));
    clear cumExLogPiPie1;
    
    mm             = T + opts.m0;  
    nn             = opts.n0 - sum(exLogRes.LogPiPie1, 2); 
    mogParam.alpha = mm ./ nn;  
    mogParam.mm = mm;
    mogParam.nn = nn;
    exLogRes.LogAlpha = psi(mm) - reallog(nn); 
    
    ssBeta1 = reshape(mogParam.pphi, [], K)' * ones(V*T, 1) + 1; 
    if ~isfield(mogParam, 'ggamma')
        mogParam.ggamma = opts.g0 / opts.h0;
    end
    ssBeta2              = sum(ssBeta1) - cumsum(ssBeta1) + mogParam.ggamma; 
    temp                 = psi(ssBeta1 + ssBeta2);
    mogParam.ssBeta1 = ssBeta1;
    mogParam.ssBeta2 = ssBeta2;
    exLogRes.LogBetaPie  = psi(ssBeta1) - temp; 
    exLogRes.LogBetaPie1 = psi(ssBeta2) - temp; 
    cumExLogBeatPie1 = [0; cumsum(exLogRes.LogBetaPie1(1:(end-1)))];
    exLogRes.LogBeta = exLogRes.LogBetaPie + cumExLogBeatPie1; 
    exLogRes.LogBeta = exLogRes.LogBeta / sum(exLogRes.LogBeta); 
    clear cumExLogBeatPie1;
    
    gg              = K + opts.g0; 
    hh              = opts.h0 - sum(exLogRes.LogBetaPie1); 
    mogParam.ggamma = gg / hh; 
    exLogRes.LogGamma = psi(gg) - reallog(hh); 
    mogParam.gg = gg;
    mogParam.hh = hh;
    
    phiResize       = reshape(permute(mogParam.pphi, [3, 2, 1]), K, []); 
    numDataK        = phiResize * reshape(mogParam.rau, [D*N, T*V])' * ones(D*N, 1);   
    ee              = 0.5*numDataK +opts.e0; 
    rauErrSquare    = bsxfun(@times, mogParam.rau, reshape(exErrSquare, [D, N, 1, V])); 
    rauPhiErrSquare = phiResize * reshape(rauErrSquare, [N*D, T*V])' * ones(N*D, 1); 
    ff              = opts.f0 + 0.5 * rauPhiErrSquare; 
    mogParam.ee = ee;
    mogParam.ff = ff;
    mogParam.xi     = ee ./ ff; 
    exLogRes.LogXi = psi(ee) - reallog(ff); 
end

function [mogParam, lowRankRes, exErrSquare, exLogRes] = hdp_multi_low_rank(noiseData, mogParam, lowRankRes, opts, exLogRes)
    [D, N, V] = size(noiseData);
    r       = size(lowRankRes.L, 2);
    [~, T, K] = size(mogParam.pphi);
    
    aa    = 0.5 * D + opts.a0;   
    lproL = mtimesx(permute(lowRankRes.L, [2, 1, 3]), lowRankRes.L); 
    bb    = zeros(V, r);
    for jj = 1:V
        bb(jj, :) = 0.5 * diag(lproL(:, :, jj)) + 0.5 * diag(sum(lowRankRes.sigmaL(:, :, :, jj), 3)) + opts.b0;
    end
    mogParam.aa = aa;
    mogParam.bb = bb;
    mogParam.lambda = aa ./ bb;  
    exLogRes.LogLambda = psi(aa) - reallog(bb); 
    
    phiXk0 = reshape(mogParam.pphi, [], K) * mogParam.xi; 
    phiXk = reshape(phiXk0, V, T); 
    clear phiXk0;
    
    exRjj = calculate_RiR(lowRankRes.R, lowRankRes.sigmaR); 
    resizeExRjj = reshape(exRjj, r^2, []);  
    for jj = 1:V  
        for ii = 1:D  
            rauPhiXk = permute(mogParam.rau(ii, :, :, jj), [2, 3, 1, 4]) * phiXk(jj, :)'; 
            precisionVI = reshape(resizeExRjj * rauPhiXk, [r, r]) + diag(mogParam.lambda(jj, :));
            lowRankRes.sigmaL(:,:,ii,jj) = precisionVI^(-1);
            lowRankRes.L(ii, :, jj) = (rauPhiXk' .* noiseData(ii, :, jj)) * lowRankRes.R' * lowRankRes.sigmaL(:, :, ii, jj);
        end
    end
    clear rauPhiXk exRjj resizeExRjj;
    
    exLii = calculate_RiR(permute(lowRankRes.L, [2, 1, 3]), lowRankRes.sigmaL); 
    
    cc           = 0.5 * N + opts.c0; 
    dd           = 0.5 * diag(lowRankRes.R * lowRankRes.R') + 0.5 * diag(sum(lowRankRes.sigmaR, 3)) + opts.d0;
    mogParam.cc = cc;
    mogParam.dd = dd;
    mogParam.tau = cc ./ dd; 
    exLogRes.LogTau = psi(cc) - reallog(dd); 
    
    resizeExLii = reshape(exLii, r^2, []);  
    for jj = 1:N 
        rauPhiXk2 = sum(bsxfun(@times, permute(mogParam.rau(:, jj, :, :), [1, 4, 3, 2]),...
                            reshape(phiXk, [1, V, T])), 3);   
        precisionjj = reshape(resizeExLii * rauPhiXk2(:), [r, r]) + diag(mogParam.tau);
        lowRankRes.sigmaR(:, :, jj) = precisionjj^(-1);
        rauPhiXkData = rauPhiXk2 .* reshape(noiseData(:, jj, :), [D, V]);  
        lowRankRes.R(:, jj) = lowRankRes.sigmaR(:, :, jj) * ...
                                   (reshape(permute(lowRankRes.L, [2,1,3]), r, []) * rauPhiXkData(:));
    end
    clear resizeExLii rauPhiXk2 rauPhiXkData;
    
    exRjj = calculate_RiR(lowRankRes.R, lowRankRes.sigmaR);  
    
    matLii0= reshape(exLii, [r^2, D, V]); 
    clear exLii;
    matLii = permute(matLii0, [2, 1, 3]);  
    clear matLii0;
    matRjj = reshape(exRjj, [r^2, N]);  
    clear exRjj;
    
    XReconstruct = mtimesx(lowRankRes.L, repmat(lowRankRes.R, [1, 1, V]));
    LRPro = mtimesx(matLii, repmat(matRjj, [1, 1, V]));  
    
    exErrSquare = noiseData.^2 + LRPro - 2 * noiseData.*XReconstruct;
    
    clear LRPro XReconstruct matLii matRjj;
end

function exUiU = calculate_RiR(U, sigmaU)
    if length(size(U)) == 2
        [r, N] = size(U);
        UasTensor1 = reshape(U, [r,1,N]); 
        UasTensor2 = reshape(U, [1,r,N]);
        exUiU = mtimesx(UasTensor1, UasTensor2) + sigmaU;
    else
        [r, N, V] = size(U);
        UasTensor1 = reshape(U, [r, 1, N, V]); 
        UasTensor2 = reshape(U, [1, r, N, V]);
        exUiU = mtimesx(UasTensor1, UasTensor2) + sigmaU;
    end
end

function [mogParam, exLogGauss] = hdp_multi_exp(mogParam, exErrSquare, exLogRes, opts)
    [D, N, ~, ~] = size(mogParam.rau);
    [V, T, K] = size(mogParam.pphi);
    
    xikErr = bsxfun(@times, exErrSquare, reshape(mogParam.xi, [1, 1, 1, K])); 
    exLogGauss = -0.5*(bsxfun(@minus, xikErr, reshape(exLogRes.LogXi, [1, 1, 1, K]))) - 0.5 * log(2*pi); 
    clear xikErr;
    
    rauResize = reshape(mogParam.rau, [D*N, T, V]); 
    gaussResize = reshape(exLogGauss, [D*N, V, K]); 
    pphi0 = zeros(T, K, V);
    for jj = 1:V
        pphi0(:,:,jj) = rauResize(:, :, jj)' * permute(gaussResize(:, jj, :), [1, 3, 2]);  
    end
    clear rauResize;
    pphi0 = permute(pphi0, [3,1,2]);
    pphi0 = bsxfun(@plus, pphi0, reshape(exLogRes.LogBeta, [1,1,K]));
    pphi0 = exp(bsxfun(@minus, pphi0, logsumexp(pphi0, 3)));
    mogParam.pphi = pphi0;
    
    rau0 = zeros(D*N, T, V); 
    for jj = 1:V
        rau0(:, :, jj) = permute(gaussResize(:, jj, :), [1,3,2]) * permute(mogParam.pphi(jj,:,:), [3,2,1]);
    end
    rau0 = permute(rau0, [1,3,2]); 
    rau0 = bsxfun(@plus, rau0, reshape(exLogRes.LogPi, [1, V, T])); 
    rau0 = exp(bsxfun(@minus, rau0, logsumexp(rau0, 3))); 
    rau0 = permute(rau0, [1,3,2]); 
    mogParam.rau = reshape(rau0, [D, N, T, V]);
    clear rau0 pphi0;
end

function F_val = low_bound_multi(mogParam, lowRankRes, opts, exLogGauss, exLogRes)
    [V, T, K] = size(mogParam.pphi);
    [D, dim, ~]  = size(lowRankRes.L);
    N         = size(lowRankRes.R, 2);
    F_val = 0;
    
    rauResize = reshape(mogParam.rau, [D*N, T, V]);
    gaussResize = reshape(exLogGauss, [D*N, V, K]);
    phiGauss = zeros(D*N, T, V);
    for jj = 1:V
        phiGauss(:,:,jj) = permute(gaussResize(:, jj, :), [1,3,2]) * permute(mogParam.pphi(jj,:,:), [3,2,1]);
    end
    rauPhiGauss = phiGauss .* rauResize; 
    F_val = F_val + sum(rauPhiGauss(:));
    clear phiGauss rauPhiGauss gaussResize;
    
    exLrr = zeros(V, dim);
    temp = mtimesx(permute(lowRankRes.L, [2, 1, 3]), lowRankRes.L);  
    for jj = 1:V
        exLrr(jj, :) = diag(temp(:, :, jj))+diag(sum(lowRankRes.sigmaL(:, :, :, jj), 3));
    end
    exRrr = diag(lowRankRes.R * lowRankRes.R') + diag(sum(lowRankRes.sigmaR, 3)); 
    F_val = F_val + 0.5*sum(sum(D*exLogRes.LogLambda - D*log(2*pi) - mogParam.lambda.*exLrr));
    F_val = F_val + 0.5*sum(N*exLogRes.LogTau - N*log(2*pi) - mogParam.tau.*exRrr);
    clear temp exLrr exRrr;
    
    F_val = F_val + sum(sum(opts.a0*log(opts.b0) - gammaln(opts.a0) + (opts.a0-1)*exLogRes.LogLambda...
            - opts.b0*mogParam.lambda));
    
    F_val = F_val + sum(opts.c0*log(opts.d0) - gammaln(opts.c0) + (opts.c0-1)*exLogRes.LogTau...
                  - opts.d0*mogParam.tau);
    
    phiExLogBeta = reshape(mogParam.pphi, [], K) * exLogRes.LogBeta;
    F_val = F_val + sum(phiExLogBeta);
    clear phiExLogBeta;
    
    F_val = F_val + sum(exLogRes.LogGamma + (mogParam.ggamma-1)*exLogRes.LogBetaPie1);
    
    F_val = F_val + opts.g0*log(opts.h0) - gammaln(opts.g0) + (opts.g0-1)*exLogRes.LogGamma ...
                    - opts.h0*mogParam.ggamma;
    
    rauExLogPi = bsxfun(@times, permute(rauResize, [1, 3, 2]), reshape(exLogRes.LogPi, [1,V,T])); 
    F_val = F_val + sum(rauExLogPi(:));
    clear rauExLogPi rauResize;
    
    alphaExPi = bsxfun(@times, mogParam.alpha-1, exLogRes.LogPiPie1);
    F_val = F_val + sum(sum(bsxfun(@plus, alphaExPi, exLogRes.LogAlpha)));
    clear alphaExPi;
    
    F_val = F_val + sum(opts.m0*log(opts.n0) - gammaln(opts.m0) + (opts.m0-1)*exLogRes.LogAlpha...
                - opts.n0*mogParam.alpha);
    
    F_val = F_val + sum(opts.e0*log(opts.f0) - gammaln(opts.e0) ...
            + (opts.e0-1)*exLogRes.LogXi - opts.f0*mogParam.xi);
    
    for jj = 1:V
        for ii= 1:D
            cholLi = chol(lowRankRes.sigmaL(:, :, ii, jj));
            logDetLi = sum(reallog(diag(cholLi)));
            F_val = F_val + 0.5*dim*(1+log(2*pi)) + logDetLi;
        end
    end
    
    for jj=1:N
        cholRj = chol(lowRankRes.sigmaR(:,:,jj));
        logDetRj = sum(reallog(diag(cholRj)));
        F_val = F_val + 0.5*dim*(1+log(2*pi)) + logDetRj;
    end
    
    F_val = F_val + sum(sum(mogParam.aa - reallog(mogParam.bb) + gammaln(mogParam.aa) ...
            + (1-mogParam.aa) .* psi(mogParam.aa)));
    
    F_val = F_val + sum(mogParam.cc - reallog(mogParam.dd) + gammaln(mogParam.cc) ...
            + (1-mogParam.cc) .* psi(mogParam.cc));
    
    F_val = F_val + sum(mogParam.ee - reallog(mogParam.ff) + gammaln(mogParam.ee) + (1-mogParam.ee) .* psi(mogParam.ee));
    
    logPhi = log(mogParam.pphi);
    logPhi(isinf(logPhi)) = 0;
    phiLogPhi = mogParam.pphi .* logPhi;
    F_val = F_val - sum(phiLogPhi(:));
    clear phiLogPhi logPhi;
    
    bLogss = betaln(mogParam.ssBeta1, mogParam.ssBeta2);
    entropyBetaPie = bLogss - (mogParam.ssBeta1-1) .* psi(mogParam.ssBeta1) - (mogParam.ssBeta2-1) .* psi(mogParam.ssBeta2) ...
                     + (mogParam.ssBeta1+mogParam.ssBeta2-2) .* psi(mogParam.ssBeta1+mogParam.ssBeta2);
    F_val = F_val + sum(entropyBetaPie(:));
    clear bLogss entropyBetaPie;
    
    F_val = F_val + mogParam.gg - reallog(mogParam.hh) + gammaln(mogParam.gg)...
                  + (1-mogParam.gg)*psi(mogParam.gg);
    
    logRau = log(mogParam.rau);
    logRau(isinf(logRau)) = 0;
    rauLogRau = mogParam.rau .* logRau;
    F_val = F_val - sum(rauLogRau(:));
    clear rauLogRau logRau;
    
    bLog = betaln(mogParam.rrPi1, mogParam.rrPi2);
    entropyPi = bLog - (mogParam.rrPi1-1) .* psi(mogParam.rrPi1) - (mogParam.rrPi2-1) .* psi(mogParam.rrPi2) ...
                + (mogParam.rrPi1+mogParam.rrPi2-2) .* psi(mogParam.rrPi1+mogParam.rrPi2); 
    F_val = F_val + sum(entropyPi(:));
    clear entropyPi;
    
    F_val = F_val + sum(mogParam.mm - reallog(mogParam.nn) + gammaln(mogParam.mm)...
            + (1-mogParam.mm).*psi(mogParam.mm));
end

function [mogParam, lowRankRes, exErrSquare, exLogRes] = hdp_multi_low_rank_somf(noiseData, D_somf,mogParam, lowRankRes, opts, exLogRes)
    [D, N, V] = size(noiseData);
    r = size(lowRankRes.L, 2);
    [~, T, K] = size(mogParam.pphi);
    
    lambdaC = opts.lambdaC;
    alphaSOMF = opts.alphaSOMF;
    
    aa = 0.5 * D + opts.a0;
    lproL = mtimesx(permute(lowRankRes.L, [2,1,3]), lowRankRes.L);
    bb = zeros(V, r);
    for jj = 1:V
        bb(jj,:) = 0.5 * diag(lproL(:,:,jj)) + 0.5 * diag(sum(lowRankRes.sigmaL(:,:,:,jj),3)) + opts.b0;
    end
    mogParam.lambda = aa ./ bb;
    exLogRes.LogLambda = psi(aa) - reallog(bb);
    
    phiXk = reshape(reshape(mogParam.pphi, [], K) * mogParam.xi, V, T);
    
    N_lra = mtimesx(lowRankRes.L, repmat(lowRankRes.R, [1,1,V]));
    TargetT = N_lra + alphaSOMF * (noiseData - N_lra - D_somf);
    
    R_pinv = pinv(lowRankRes.R); 
    
    exRjj = calculate_RiR(lowRankRes.R, lowRankRes.sigmaR);
    resizeExRjj = reshape(exRjj, r^2, []);
    
    for v = 1:V
        L_target = TargetT(:,:,v) * R_pinv; 
        
        for d = 1:D
            rauPhiXk = permute(mogParam.rau(d,:,:,v), [2,3,1]) * phiXk(v,:)';
            precisionVI = reshape(resizeExRjj * rauPhiXk, [r,r]) + diag(mogParam.lambda(v,:));
            sigmaL_dv = inv(precisionVI + 1e-8*eye(r));
            lowRankRes.sigmaL(:,:,d,v) = sigmaL_dv;
            
            L_stat = (rauPhiXk' .* noiseData(d,:,v)) * lowRankRes.R' * sigmaL_dv;
            
            lowRankRes.L(d,:,v) = (1 - lambdaC) * L_stat + lambdaC * L_target(d,:);
        end
    end
    
    exLii = calculate_RiR(permute(lowRankRes.L, [2,1,3]), lowRankRes.sigmaL);
    resizeExLii = reshape(exLii, r^2, []);
    for j = 1:N
        rauPhiXk2 = sum(bsxfun(@times, permute(mogParam.rau(:,j,:,:), [1,4,3,2]), ...
                      reshape(phiXk, [1,V,T])), 3); 
        
        precisionjj = reshape(resizeExLii * rauPhiXk2(:), [r,r]) + diag(mogParam.tau);
        sigmaR = inv(precisionjj);
        weighted_data = rauPhiXk2 .* reshape(noiseData(:,j,:), [D,V]);
        lowRankRes.R(:,j) = sigmaR * (reshape(permute(lowRankRes.L, [2,1,3]), r, []) * weighted_data(:));
        lowRankRes.sigmaR(:,:,j) = sigmaR;
    end
    
    cc = 0.5*N + opts.c0;
    dd = 0.5*diag(lowRankRes.R * lowRankRes.R') + 0.5*diag(sum(lowRankRes.sigmaR,3)) + opts.d0;
    mogParam.tau = cc ./ dd;
    exLogRes.LogTau = psi(cc) - reallog(dd);
    
    exErrSquare = noiseData.^2 + ...
                 mtimesx(permute(reshape(exLii, [r^2,D,V]), [2,1,3]), ...
                 repmat(reshape(calculate_RiR(lowRankRes.R, lowRankRes.sigmaR), [r^2,N]), [1,1,V])) - ...
                 2*noiseData.*mtimesx(lowRankRes.L, repmat(lowRankRes.R, [1,1,V]));
end